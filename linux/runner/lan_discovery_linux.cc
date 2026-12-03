#include "lan_discovery_linux.h"

#include <arpa/inet.h>
#include <avahi-client/client.h>
#include <avahi-client/lookup.h>
#include <avahi-client/publish.h>
#include <avahi-common/address.h>
#include <avahi-common/error.h>
#include <avahi-common/malloc.h>
#include <avahi-common/strlst.h>
#include <avahi-glib/glib-watch.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <map>
#include <string>
#include <vector>

namespace {

constexpr char kLanDiscoveryChannel[] = "org.mewx.wenku8/lan_discovery";
constexpr char kServiceType[] = "_wenkuread._tcp";
constexpr size_t kMaxServices = 64;

struct FoundService {
  std::string id;
  std::string name;
  std::string host;
  int port = 0;
};

struct LanDiscoveryState {
  FlMethodChannel* channel = nullptr;
  AvahiGLibPoll* poll = nullptr;
  AvahiClient* client = nullptr;
  AvahiEntryGroup* group = nullptr;
  AvahiServiceBrowser* browser = nullptr;
  std::map<std::string, AvahiServiceResolver*> resolvers;
  std::map<std::string, FoundService> found;
  std::string own_id;
  std::string label;
  int port = 0;
  bool active = false;
  bool ready_sent = false;
  bool failure_sent = false;
};

bool IsValidDeviceId(const std::string& id) {
  if (id.size() != 32) return false;
  for (unsigned char c : id) {
    if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) {
      return false;
    }
  }
  return true;
}

bool IsPrivateIPv4(uint32_t network_order_addr) {
  const uint32_t ip = ntohl(network_order_addr);
  const uint32_t first = (ip >> 24) & 0xFF;
  const uint32_t second = (ip >> 16) & 0xFF;
  return first == 127 || first == 10 || (first == 192 && second == 168) ||
         (first == 172 && second >= 16 && second <= 31) ||
         (first == 169 && second == 254);
}

bool HasControlCharsOrBlank(const std::string& text) {
  if (!g_utf8_validate(text.c_str(), static_cast<gssize>(text.size()), nullptr)) {
    return true;
  }
  bool has_non_ws = false;
  for (unsigned char c : text) {
    if (c < 0x20 || c == 0x7F) return true;
    if (c != ' ' && c != '\t') has_non_ws = true;
  }
  return !has_non_ws;
}

size_t Utf16CodeUnits(const std::string& utf8) {
  glong len = 0;
  g_autofree gunichar2* u16 =
      g_utf8_to_utf16(utf8.c_str(), static_cast<glong>(utf8.size()), nullptr,
                      &len, nullptr);
  if (!u16) return utf8.size();
  return static_cast<size_t>(len);
}

std::string SanitizeHostPrefix(const char* raw, size_t max_chars) {
  if (!raw || !*raw ||
      !g_utf8_validate(raw, -1, nullptr)) {
    return "Linux";
  }
  std::string clean;
  for (const char* p = raw; *p != '\0'; p = g_utf8_next_char(p)) {
    const gunichar ch = g_utf8_get_char(p);
    if (ch < 0x20 || ch == 0x7F) continue;
    const char* next = g_utf8_next_char(p);
    clean.append(p, static_cast<size_t>(next - p));
    if (g_utf8_strlen(clean.c_str(), static_cast<gssize>(clean.size())) >=
        static_cast<glong>(max_chars)) {
      break;
    }
  }
  while (!clean.empty() && (clean.front() == ' ' || clean.front() == '\t')) {
    clean.erase(clean.begin());
  }
  while (!clean.empty() && (clean.back() == ' ' || clean.back() == '\t')) {
    clean.pop_back();
  }
  return clean.empty() ? "Linux" : clean;
}

std::string ServiceKey(AvahiIfIndex interface, AvahiProtocol protocol,
                       const char* name, const char* type, const char* domain) {
  return std::to_string(interface) + "|" + std::to_string(protocol) + "|" +
         (name ? name : "") + "|" + (type ? type : "") + "|" +
         (domain ? domain : "");
}

void PublishDevices(LanDiscoveryState* state) {
  if (!state || !state->channel) return;
  std::map<std::string, FoundService> unique;
  for (const auto& entry : state->found) {
    unique[entry.second.id] = entry.second;
  }
  g_autoptr(FlValue) list = fl_value_new_list();
  for (const auto& entry : unique) {
    const FoundService& d = entry.second;
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(map, "id", fl_value_new_string(d.id.c_str()));
    fl_value_set_string_take(map, "name", fl_value_new_string(d.name.c_str()));
    fl_value_set_string_take(map, "host", fl_value_new_string(d.host.c_str()));
    fl_value_set_string_take(map, "port", fl_value_new_int(d.port));
    fl_value_append(list, map);
  }
  fl_method_channel_invoke_method(state->channel, "devices", list, nullptr,
                                  nullptr, nullptr);
}

void EmitFailure(LanDiscoveryState* state) {
  if (!state || !state->channel) return;
  if (!state->found.empty()) {
    state->found.clear();
    PublishDevices(state);
  }
  if (!state->failure_sent) {
    state->failure_sent = true;
    state->ready_sent = false;
    fl_method_channel_invoke_method(state->channel, "failure", nullptr, nullptr,
                                    nullptr, nullptr);
  }
}

void StopDiscovery(LanDiscoveryState* state, bool emit_devices) {
  state->active = false;
  state->ready_sent = false;
  state->failure_sent = false;

  for (auto& entry : state->resolvers) {
    if (entry.second) avahi_service_resolver_free(entry.second);
  }
  state->resolvers.clear();
  state->found.clear();

  if (state->browser) {
    avahi_service_browser_free(state->browser);
    state->browser = nullptr;
  }
  if (state->group) {
    avahi_entry_group_free(state->group);
    state->group = nullptr;
  }
  if (state->client) {
    avahi_client_free(state->client);
    state->client = nullptr;
  }
  if (state->poll) {
    avahi_glib_poll_free(state->poll);
    state->poll = nullptr;
  }
  state->own_id.clear();
  state->label.clear();
  state->port = 0;

  if (emit_devices) {
    PublishDevices(state);
  }
}

bool ExtractTxtField(AvahiStringList* txt, const char* target_key,
                     std::string* out) {
  AvahiStringList* item = avahi_string_list_find(txt, target_key);
  if (!item) return false;
  char* key = nullptr;
  char* value = nullptr;
  size_t size = 0;
  const int rc = avahi_string_list_get_pair(item, &key, &value, &size);
  if (key) avahi_free(key);
  if (rc != 0 || !value) {
    if (value) avahi_free(value);
    return false;
  }
  out->assign(value, size);
  avahi_free(value);
  return true;
}

void OnResolverEvent(AvahiServiceResolver* r, AvahiIfIndex interface,
                     AvahiProtocol protocol, AvahiResolverEvent event,
                     const char* name, const char* type, const char* domain,
                     const char* /*host_name*/, const AvahiAddress* address,
                     uint16_t port, AvahiStringList* txt,
                     AvahiLookupResultFlags /*flags*/, void* userdata) {
  auto* state = static_cast<LanDiscoveryState*>(userdata);
  if (!state || !state->active) return;

  const std::string key = ServiceKey(interface, protocol, name, type, domain);
  if (event == AVAHI_RESOLVER_FAILURE) {
    if (state->found.erase(key) > 0) {
      PublishDevices(state);
    }
    return;
  }
  if (event != AVAHI_RESOLVER_FOUND || !address ||
      address->proto != AVAHI_PROTO_INET) {
    return;
  }
  if (!IsPrivateIPv4(address->data.ipv4.address) || port < 1024) {
    return;
  }

  std::string peer_id, version, peer_name;
  if (!ExtractTxtField(txt, "v", &version) || version != "1" ||
      !ExtractTxtField(txt, "id", &peer_id) || !IsValidDeviceId(peer_id) ||
      peer_id == state->own_id || !ExtractTxtField(txt, "name", &peer_name) ||
      HasControlCharsOrBlank(peer_name) || Utf16CodeUnits(peer_name) > 64) {
    if (state->found.erase(key) > 0) {
      PublishDevices(state);
    }
    return;
  }

  char ip_buf[AVAHI_ADDRESS_STR_MAX] = {};
  avahi_address_snprint(ip_buf, sizeof(ip_buf), address);
  if (ip_buf[0] == '\0') return;

  FoundService next{peer_id, peer_name, ip_buf, static_cast<int>(port)};
  auto it = state->found.find(key);
  if (it == state->found.end() || it->second.id != next.id ||
      it->second.name != next.name || it->second.host != next.host ||
      it->second.port != next.port) {
    state->found[key] = std::move(next);
    PublishDevices(state);
  }
}

void OnBrowserEvent(AvahiServiceBrowser* b, AvahiIfIndex interface,
                    AvahiProtocol protocol, AvahiBrowserEvent event,
                    const char* name, const char* type, const char* domain,
                    AvahiLookupResultFlags /*flags*/, void* userdata) {
  auto* state = static_cast<LanDiscoveryState*>(userdata);
  if (!state || !state->active) return;

  if (event == AVAHI_BROWSER_FAILURE) {
    EmitFailure(state);
    return;
  }
  if (!name || strncmp(name, "wenku-", 6) != 0) {
    return;
  }

  const std::string key = ServiceKey(interface, protocol, name, type, domain);
  if (event == AVAHI_BROWSER_NEW) {
    if (state->resolvers.count(key) == 0 &&
        state->resolvers.size() < kMaxServices) {
      AvahiClient* client = avahi_service_browser_get_client(b);
      AvahiServiceResolver* resolver = avahi_service_resolver_new(
          client, interface, protocol, name, type, domain, AVAHI_PROTO_INET,
          static_cast<AvahiLookupFlags>(0), OnResolverEvent, state);
      if (resolver) {
        state->resolvers[key] = resolver;
      }
    }
  } else if (event == AVAHI_BROWSER_REMOVE) {
    auto it = state->resolvers.find(key);
    if (it != state->resolvers.end()) {
      if (it->second) avahi_service_resolver_free(it->second);
      state->resolvers.erase(it);
    }
    if (state->found.erase(key) > 0) {
      PublishDevices(state);
    }
  }
}

void OnEntryGroupState(AvahiEntryGroup* /*g*/, AvahiEntryGroupState group_state,
                       void* userdata) {
  auto* state = static_cast<LanDiscoveryState*>(userdata);
  if (!state || !state->active) return;
  if (group_state == AVAHI_ENTRY_GROUP_FAILURE ||
      group_state == AVAHI_ENTRY_GROUP_COLLISION) {
    EmitFailure(state);
  }
}

bool RegisterService(AvahiClient* client, LanDiscoveryState* state) {
  if (!state->group) {
    state->group = avahi_entry_group_new(client, OnEntryGroupState, state);
    if (!state->group) return false;
  }
  if (!avahi_entry_group_is_empty(state->group)) {
    return true;
  }

  const std::string service_name = "wenku-" + state->own_id.substr(0, 12);
  AvahiStringList* txt = nullptr;
  txt = avahi_string_list_add_pair(txt, "id", state->own_id.c_str());
  txt = avahi_string_list_add_pair(txt, "name", state->label.c_str());
  txt = avahi_string_list_add_pair(txt, "v", "1");

  const int add_rc = avahi_entry_group_add_service_strlst(
      state->group, AVAHI_IF_UNSPEC, AVAHI_PROTO_UNSPEC,
      static_cast<AvahiPublishFlags>(0), service_name.c_str(), kServiceType,
      nullptr, nullptr, static_cast<uint16_t>(state->port), txt);
  avahi_string_list_free(txt);
  if (add_rc < 0) {
    return false;
  }
  return avahi_entry_group_commit(state->group) >= 0;
}

void OnClientState(AvahiClient* client, AvahiClientState client_state,
                   void* userdata) {
  auto* state = static_cast<LanDiscoveryState*>(userdata);
  if (!state || !state->active) return;

  switch (client_state) {
    case AVAHI_CLIENT_S_RUNNING: {
      const bool advertised = RegisterService(client, state);
      if (!state->browser) {
        state->browser = avahi_service_browser_new(
            client, AVAHI_IF_UNSPEC, AVAHI_PROTO_UNSPEC, kServiceType, nullptr,
            static_cast<AvahiLookupFlags>(0), OnBrowserEvent, state);
      }
      if (advertised && state->browser) {
        state->failure_sent = false;
        if (!state->ready_sent) {
          state->ready_sent = true;
          fl_method_channel_invoke_method(state->channel, "ready", nullptr,
                                          nullptr, nullptr, nullptr);
        }
      } else {
        EmitFailure(state);
      }
      break;
    }
    case AVAHI_CLIENT_S_COLLISION:
    case AVAHI_CLIENT_S_REGISTERING:
      if (state->group) {
        avahi_entry_group_reset(state->group);
      }
      break;
    case AVAHI_CLIENT_CONNECTING:
    case AVAHI_CLIENT_FAILURE:
      EmitFailure(state);
      break;
  }
}

void HandleLanDiscoveryCall(FlMethodChannel* /*channel*/,
                            FlMethodCall* method_call, gpointer user_data) {
  auto* state = static_cast<LanDiscoveryState*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

  if (strcmp(method, "start") == 0) {
    if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
      fl_method_call_respond_error(
          method_call, "LAN_DISCOVERY",
          "设备发现参数无效，请重新开启局域网续读", nullptr, nullptr);
      return;
    }
    FlValue* id_val = fl_value_lookup_string(args, "id");
    FlValue* port_val = fl_value_lookup_string(args, "port");
    if (!id_val || fl_value_get_type(id_val) != FL_VALUE_TYPE_STRING ||
        !port_val || fl_value_get_type(port_val) != FL_VALUE_TYPE_INT) {
      fl_method_call_respond_error(
          method_call, "LAN_DISCOVERY",
          "设备发现参数无效，请重新开启局域网续读", nullptr, nullptr);
      return;
    }
    const std::string id = fl_value_get_string(id_val);
    const int64_t port = fl_value_get_int(port_val);
    if (!IsValidDeviceId(id) || port < 1024 || port > 65535) {
      fl_method_call_respond_error(
          method_call, "LAN_DISCOVERY",
          "设备发现参数无效，请重新开启局域网续读", nullptr, nullptr);
      return;
    }

    StopDiscovery(state, false);
    state->active = true;
    state->own_id = id;
    state->port = static_cast<int>(port);
    state->label = SanitizeHostPrefix(g_get_host_name(), 40) + " · " +
                   id.substr(id.size() - 4);

    // Return the host label first so Dart's _channel.invokeMethod('start')
    // resolves cleanly before async Avahi callbacks fire.
    g_autoptr(FlValue) response = fl_value_new_string(state->label.c_str());
    fl_method_call_respond_success(method_call, response, nullptr);

    state->poll = avahi_glib_poll_new(nullptr, G_PRIORITY_DEFAULT);
    if (!state->poll) {
      EmitFailure(state);
      return;
    }
    int error = 0;
    state->client =
        avahi_client_new(avahi_glib_poll_get(state->poll),
                         AVAHI_CLIENT_NO_FAIL, OnClientState, state, &error);
    if (!state->client) {
      EmitFailure(state);
    }
    return;
  }

  if (strcmp(method, "stop") == 0) {
    StopDiscovery(state, true);
    fl_method_call_respond_success(method_call, nullptr, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(method_call, nullptr);
}

void DestroyLanDiscoveryState(gpointer user_data) {
  auto* state = static_cast<LanDiscoveryState*>(user_data);
  if (!state) return;
  StopDiscovery(state, false);
  state->channel = nullptr;
  delete state;
}

}  // namespace

void lan_discovery_linux_register(FlPluginRegistry* registry) {
  g_autoptr(FlPluginRegistrar) registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry,
                                                  "LanDiscoveryLinuxPlugin");
  auto* state = new LanDiscoveryState();
  FlBinaryMessenger* messenger = fl_plugin_registrar_get_messenger(registrar);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  state->channel = fl_method_channel_new(messenger, kLanDiscoveryChannel,
                                         FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      state->channel, HandleLanDiscoveryCall, state, DestroyLanDiscoveryState);
}
