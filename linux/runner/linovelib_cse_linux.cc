#include "linovelib_cse_linux.h"

#include <ctype.h>
#include <gio/gio.h>
#include <jsc/jsc.h>
#include <webkit2/webkit2.h>

#include <cstring>
#include <memory>
#include <string>

namespace {

constexpr char kCseChannel[] = "org.mewx.wenku8/linovelib_cse";
constexpr char kCseCx[] = "649de34f5e63448cb";
constexpr guint kFetchTimeoutMs = 8500;
constexpr guint kPollIntervalMs = 160;
constexpr guint kInitialPollDelayMs = 120;

std::string Trim(const char* raw) {
  if (!raw) return {};
  std::string s(raw);
  size_t start = 0;
  while (start < s.size() && g_ascii_isspace(s[start])) start++;
  size_t end = s.size();
  while (end > start && g_ascii_isspace(s[end - 1])) end--;
  return s.substr(start, end - start);
}

std::string BuildCseUrl(const std::string& query, int page) {
  if (query.empty()) {
    return std::string("https://cse.google.com/cse?cx=") + kCseCx +
           "#gsc.tab=0";
  }
  g_autofree gchar* encoded = g_uri_escape_string(query.c_str(), nullptr, TRUE);
  std::string hash = std::string("gsc.tab=0&gsc.q=") + encoded;
  if (page > 1) {
    hash += "&gsc.page=" + std::to_string(page);
  }
  return std::string("https://cse.google.com/cse?cx=") + kCseCx +
         "&q=" + encoded + "#" + hash;
}

int ExtractNovelIdFromPath(const char* path) {
  if (!path) return 0;
  constexpr char kPrefix[] = "/novel/";
  constexpr size_t kPrefixLen = sizeof(kPrefix) - 1;
  if (strncmp(path, kPrefix, kPrefixLen) != 0) return 0;
  const char* p = path + kPrefixLen;
  if (!g_ascii_isdigit(*p)) return 0;
  gint64 id = 0;
  while (g_ascii_isdigit(*p)) {
    id = id * 10 + (*p - '0');
    if (id > 0x0fffffff) return 0;
    p++;
  }
  if (id <= 0) return 0;
  if (*p == '\0' || *p == '/' || strcmp(p, ".html") == 0) {
    return static_cast<int>(id);
  }
  return 0;
}

int ExtractWebsiteBookIdFromUri(const char* raw_url, int depth = 0) {
  if (!raw_url || !*raw_url) return 0;
  g_autoptr(GError) error = nullptr;
  g_autoptr(GUri) uri = g_uri_parse(raw_url, G_URI_FLAGS_NONE, &error);
  if (!uri) return 0;

  const char* raw_host = g_uri_get_host(uri);
  std::string host;
  if (raw_host) {
    g_autofree gchar* lower = g_ascii_strdown(raw_host, -1);
    host = lower;
  }
  if (host == "linovelib.com" ||
      (host.size() > 14 &&
       host.compare(host.size() - 14, 14, ".linovelib.com") == 0)) {
    return ExtractNovelIdFromPath(g_uri_get_path(uri));
  }

  if (depth >= 2) return 0;
  const char* query = g_uri_get_query(uri);
  if (!query || !*query) return 0;

  g_autoptr(GHashTable) params =
      g_uri_parse_params(query, -1, "&", G_URI_PARAMS_NONE, nullptr);
  if (!params) return 0;

  for (const char* key : {"q", "url", "uddg"}) {
    const char* nested =
        static_cast<const char*>(g_hash_table_lookup(params, key));
    if (nested) {
      int id = ExtractWebsiteBookIdFromUri(nested, depth + 1);
      if (id > 0) return id;
    }
  }
  return 0;
}

bool IsGoogleSearchHost(const char* raw_url) {
  if (!raw_url) return false;
  g_autoptr(GUri) uri = g_uri_parse(raw_url, G_URI_FLAGS_NONE, nullptr);
  if (!uri) return false;
  const char* raw_host = g_uri_get_host(uri);
  if (!raw_host) return false;
  g_autofree gchar* lower = g_ascii_strdown(raw_host, -1);
  return strcmp(lower, "cse.google.com") == 0 ||
         strcmp(lower, "www.google.com") == 0 ||
         strcmp(lower, "google.com") == 0;
}

void EnsureCookieStorageConfigured() {
  static bool configured = false;
  if (configured) return;
  configured = true;

  const char* cache_base = g_get_user_cache_dir();
  if (!cache_base || !*cache_base) return;
  g_autofree gchar* dir =
      g_build_filename(cache_base, "wenku8_flutter", nullptr);
  g_mkdir_with_parents(dir, 0700);
  g_autofree gchar* cookie_path =
      g_build_filename(dir, "cse-cookies.sqlite", nullptr);

  WebKitWebContext* context = webkit_web_context_get_default();
  WebKitCookieManager* cookies =
      webkit_web_context_get_cookie_manager(context);
  webkit_cookie_manager_set_persistent_storage(
      cookies, cookie_path, WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);
  webkit_cookie_manager_set_accept_policy(cookies,
                                          WEBKIT_COOKIE_POLICY_ACCEPT_ALWAYS);
}

std::string BuildExtractScript(int requested_page, gint64 elapsed_ms) {
  return "(function() {"
         "  try {"
         "    var href = location.href || '';"
         "    if (href.indexOf('/sorry/') >= 0 ||"
         "        document.querySelector('#recaptcha, .g-recaptcha, "
         "iframe[src*=\"recaptcha\"], form[action*=\"sorry\"]')) {"
         "      return {status: 'challenge', url: href};"
         "    }"
         "    var bodyText = document.body ? (document.body.innerText || '') : '';"
         "    if (/unusual traffic|\\u7cfb\\u7d71\\u5075\\u6e2c\\u5230\\u60a8\\u7684\\u96fb\\u8166\\u7db2\\u8def|detected unusual traffic/i.test(bodyText)) {"
         "      return {status: 'challenge', url: href};"
         "    }"
         "    var box = document.querySelector('.gsc-resultsbox-visible');"
         "    if (!box) {"
         "      var emptyOut = document.querySelector('.gs-no-results-result');"
         "      if (emptyOut) return {status: 'ok', items: [], currentPage: 1, totalPages: 0, hasMore: false};"
         "      return {status: 'pending'};"
         "    }"
         "    var noRes = box.querySelector('.gs-no-results-result');"
         "    if (noRes && !box.querySelector('.gsc-webResult.gsc-result a.gs-title')) {"
         "      return {status: 'ok', items: [], currentPage: " +
         std::to_string(requested_page) +
         ", totalPages: 0, hasMore: false};"
         "    }"
         "    var pages = document.querySelectorAll('.gsc-cursor-page');"
         "    var maxPage = 1;"
         "    var currentPage = 1;"
         "    for (var j = 0; j < pages.length; j++) {"
         "      var p = parseInt((pages[j].innerText || '').trim(), 10);"
         "      if (!isNaN(p) && p > maxPage) maxPage = p;"
         "      if (pages[j].classList.contains('gsc-cursor-current-page') && !isNaN(p)) currentPage = p;"
         "    }"
         "    if (" +
         std::to_string(requested_page) +
         " > 1 && pages.length > 0 && currentPage !== " +
         std::to_string(requested_page) + " && " + std::to_string(elapsed_ms) +
         " < 2400) {"
         "      return {status: 'pending'};"
         "    }"
         "    var nodes = box.querySelectorAll('.gsc-results .gsc-webResult.gsc-result');"
         "    if (!nodes || nodes.length === 0) return {status: 'pending'};"
         "    var items = [];"
         "    var seen = {};"
         "    for (var i = 0; i < nodes.length; i++) {"
         "      var node = nodes[i];"
         "      if (node.closest('.gsc-adBlock')) continue;"
         "      var link = node.querySelector('a.gs-title');"
         "      if (!link) continue;"
         "      var rawHref = link.getAttribute('data-ctorig') || link.getAttribute('href') || '';"
         "      if (!rawHref || seen[rawHref]) continue;"
         "      seen[rawHref] = true;"
         "      var title = (link.innerText || link.textContent || '').trim();"
         "      var snippetEl = node.querySelector('.gs-snippet');"
         "      var snippet = snippetEl ? (snippetEl.innerText || snippetEl.textContent || '').trim() : '';"
         "      items.push({url: rawHref, title: title, snippet: snippet});"
         "    }"
         "    if (items.length === 0) return {status: 'pending'};"
         "    return {"
         "      status: 'ok',"
         "      items: items,"
         "      currentPage: currentPage,"
         "      totalPages: maxPage,"
         "      hasMore: currentPage < maxPage"
         "    };"
         "  } catch (e) {"
         "    return {status: 'pending'};"
         "  }"
         "})();";
}

std::string JscGetString(JSCValue* obj, const char* prop) {
  if (!obj || !jsc_value_is_object(obj)) return {};
  g_autoptr(JSCValue) val = jsc_value_object_get_property(obj, prop);
  if (!val || jsc_value_is_null(val) || jsc_value_is_undefined(val)) return {};
  g_autofree char* str = jsc_value_to_string(val);
  return str ? std::string(str) : std::string();
}

int JscGetInt(JSCValue* obj, const char* prop, int fallback) {
  if (!obj || !jsc_value_is_object(obj)) return fallback;
  g_autoptr(JSCValue) val = jsc_value_object_get_property(obj, prop);
  if (!val || !jsc_value_is_number(val)) return fallback;
  return jsc_value_to_int32(val);
}

bool JscGetBool(JSCValue* obj, const char* prop, bool fallback) {
  if (!obj || !jsc_value_is_object(obj)) return fallback;
  g_autoptr(JSCValue) val = jsc_value_object_get_property(obj, prop);
  if (!val || !jsc_value_is_boolean(val)) return fallback;
  return jsc_value_to_boolean(val);
}

FlValue* MakeEmptyPayload(const char* status, const char* url = nullptr) {
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "status", fl_value_new_string(status));
  if (url) {
    fl_value_set_string_take(map, "url", fl_value_new_string(url));
  }
  fl_value_set_string_take(map, "items", fl_value_new_list());
  fl_value_set_string_take(map, "hasMore", fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "totalPages", fl_value_new_int(0));
  return map;
}

FlValue* JscResultToFlPayload(JSCValue* parsed) {
  FlValue* items_list = fl_value_new_list();
  g_autoptr(JSCValue) raw_items =
      jsc_value_object_get_property(parsed, "items");
  guint item_count = 0;
  if (raw_items && jsc_value_is_array(raw_items)) {
    g_autoptr(JSCValue) len_val =
        jsc_value_object_get_property(raw_items, "length");
    if (len_val && jsc_value_is_number(len_val)) {
      gint32 len = jsc_value_to_int32(len_val);
      if (len > 0) item_count = static_cast<guint>(len);
    }
    for (guint i = 0; i < item_count; i++) {
      g_autoptr(JSCValue) entry =
          jsc_value_object_get_property_at_index(raw_items, i);
      if (!entry || !jsc_value_is_object(entry)) continue;
      FlValue* item_map = fl_value_new_map();
      fl_value_set_string_take(
          item_map, "url",
          fl_value_new_string(JscGetString(entry, "url").c_str()));
      fl_value_set_string_take(
          item_map, "title",
          fl_value_new_string(JscGetString(entry, "title").c_str()));
      fl_value_set_string_take(
          item_map, "snippet",
          fl_value_new_string(JscGetString(entry, "snippet").c_str()));
      fl_value_append_take(items_list, item_map);
    }
  }

  size_t resolved_count = fl_value_get_length(items_list);
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "status", fl_value_new_string("ok"));
  fl_value_set_string_take(map, "items", items_list);
  fl_value_set_string_take(
      map, "currentPage",
      fl_value_new_int(JscGetInt(parsed, "currentPage", 1)));
  fl_value_set_string_take(
      map, "totalPages",
      fl_value_new_int(
          JscGetInt(parsed, "totalPages", resolved_count == 0 ? 0 : 1)));
  fl_value_set_string_take(
      map, "hasMore",
      fl_value_new_bool(JscGetBool(parsed, "hasMore", false) ? TRUE : FALSE));
  return map;
}

struct CsePluginState;

struct FetchSession {
  CsePluginState* owner = nullptr;
  FlMethodCall* call = nullptr;
  std::string query;
  int requested_page = 1;
  GtkWidget* window = nullptr;
  WebKitWebView* web_view = nullptr;
  GCancellable* cancellable = nullptr;
  guint timeout_id = 0;
  guint poll_id = 0;
  gint64 start_ms = 0;
  bool polling_started = false;
  bool done = false;
  std::shared_ptr<FetchSession> self_ref;
};

struct InteractiveSession {
  CsePluginState* owner = nullptr;
  FlMethodCall* call = nullptr;
  GtkWidget* window = nullptr;
  GtkWidget* progress = nullptr;
  WebKitWebView* web_view = nullptr;
  bool done = false;
};

struct CsePluginState {
  GtkWindow* parent_window = nullptr;
  GtkOverlay* root_overlay = nullptr;
  FlMethodChannel* channel = nullptr;
  std::shared_ptr<FetchSession> active_fetch;
  InteractiveSession* interactive = nullptr;
};

void CompleteFetch(const std::shared_ptr<FetchSession>& s, FlValue* payload) {
  if (s->done) {
    fl_value_unref(payload);
    return;
  }
  s->done = true;
  if (s->timeout_id != 0) {
    g_source_remove(s->timeout_id);
    s->timeout_id = 0;
  }
  if (s->poll_id != 0) {
    g_source_remove(s->poll_id);
    s->poll_id = 0;
  }
  if (s->cancellable) {
    g_cancellable_cancel(s->cancellable);
    g_clear_object(&s->cancellable);
  }
  if (s->web_view) {
    webkit_web_view_stop_loading(s->web_view);
    if (!s->window) {
      gtk_widget_destroy(GTK_WIDGET(s->web_view));
    }
    s->web_view = nullptr;
  }
  if (s->window) {
    gtk_widget_destroy(s->window);
    s->window = nullptr;
  }
  if (s->owner && s->owner->active_fetch == s) {
    s->owner->active_fetch.reset();
  }
  if (s->call) {
    fl_method_call_respond_success(s->call, payload, nullptr);
    g_clear_object(&s->call);
  }
  fl_value_unref(payload);
  s->self_ref.reset();
}

gboolean OnFetchTimeout(gpointer user_data) {
  auto* holder = static_cast<std::weak_ptr<FetchSession>*>(user_data);
  if (auto s = holder->lock()) {
    s->timeout_id = 0;
    CompleteFetch(s, MakeEmptyPayload("timeout"));
  }
  return G_SOURCE_REMOVE;
}

void DestroyWeakSession(gpointer data) {
  delete static_cast<std::weak_ptr<FetchSession>*>(data);
}

void ScheduleNextPoll(const std::shared_ptr<FetchSession>& s, guint delay_ms);

void OnEvaluateFinished(GObject* source_object, GAsyncResult* res,
                        gpointer user_data) {
  std::unique_ptr<std::weak_ptr<FetchSession>> holder(
      static_cast<std::weak_ptr<FetchSession>*>(user_data));
  auto s = holder->lock();
  if (!s || s->done || !s->web_view) return;

  g_autoptr(GError) error = nullptr;
  g_autoptr(JSCValue) parsed = webkit_web_view_evaluate_javascript_finish(
      WEBKIT_WEB_VIEW(source_object), res, &error);
  if (error || !parsed || !jsc_value_is_object(parsed)) {
    ScheduleNextPoll(s, kPollIntervalMs);
    return;
  }

  std::string status = JscGetString(parsed, "status");
  if (status == "ok") {
    CompleteFetch(s, JscResultToFlPayload(parsed));
  } else if (status == "challenge") {
    std::string url = JscGetString(parsed, "url");
    CompleteFetch(s, MakeEmptyPayload("challenge", url.c_str()));
  } else {
    ScheduleNextPoll(s, kPollIntervalMs);
  }
}

gboolean OnPollTick(gpointer user_data) {
  auto* holder = static_cast<std::weak_ptr<FetchSession>*>(user_data);
  auto s = holder->lock();
  if (!s || s->done || !s->web_view) return G_SOURCE_REMOVE;
  s->poll_id = 0;

  gint64 elapsed_ms = (g_get_monotonic_time() / 1000) - s->start_ms;
  std::string script = BuildExtractScript(s->requested_page, elapsed_ms);
  auto* eval_holder = new std::weak_ptr<FetchSession>(s);
  webkit_web_view_evaluate_javascript(s->web_view, script.c_str(), -1, nullptr,
                                      nullptr, s->cancellable,
                                      OnEvaluateFinished, eval_holder);
  return G_SOURCE_REMOVE;
}

void ScheduleNextPoll(const std::shared_ptr<FetchSession>& s, guint delay_ms) {
  if (s->done || s->poll_id != 0) return;
  auto* holder = new std::weak_ptr<FetchSession>(s);
  s->poll_id = g_timeout_add_full(G_PRIORITY_DEFAULT, delay_ms, OnPollTick,
                                  holder, DestroyWeakSession);
}

void OnFetchLoadChanged(WebKitWebView* /*web_view*/,
                        WebKitLoadEvent load_event,
                        gpointer user_data) {
  auto* holder = static_cast<std::weak_ptr<FetchSession>*>(user_data);
  auto s = holder->lock();
  if (!s || s->done) return;
  if (load_event == WEBKIT_LOAD_FINISHED && !s->polling_started) {
    s->polling_started = true;
    ScheduleNextPoll(s, kInitialPollDelayMs);
  }
}

gboolean OnFetchLoadFailed(WebKitWebView* /*web_view*/,
                           WebKitLoadEvent /*load_event*/,
                           gchar* /*failing_uri*/,
                           GError* /*error*/,
                           gpointer user_data) {
  auto* holder = static_cast<std::weak_ptr<FetchSession>*>(user_data);
  if (auto s = holder->lock()) {
    CompleteFetch(s, MakeEmptyPayload("error"));
  }
  return TRUE;
}

gboolean OnFetchDecidePolicy(WebKitWebView* /*web_view*/,
                             WebKitPolicyDecision* decision,
                             WebKitPolicyDecisionType decision_type,
                             gpointer /*user_data*/) {
  if (decision_type != WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
    return FALSE;
  }
  WebKitNavigationPolicyDecision* nav =
      WEBKIT_NAVIGATION_POLICY_DECISION(decision);
  WebKitNavigationAction* action =
      webkit_navigation_policy_decision_get_navigation_action(nav);
  WebKitURIRequest* request = webkit_navigation_action_get_request(action);
  const char* uri = request ? webkit_uri_request_get_uri(request) : nullptr;
  if (!uri) return FALSE;
  if (IsGoogleSearchHost(uri)) {
    return FALSE;
  }
  if (ExtractWebsiteBookIdFromUri(uri) > 0) {
    webkit_policy_decision_ignore(decision);
    return TRUE;
  }
  return FALSE;
}

void StartFetch(CsePluginState* owner, FlMethodCall* call,
                const std::string& query, int page) {
  if (owner->active_fetch) {
    CompleteFetch(owner->active_fetch, MakeEmptyPayload("superseded"));
  }

  auto s = std::make_shared<FetchSession>();
  s->self_ref = s;
  s->owner = owner;
  s->call = FL_METHOD_CALL(g_object_ref(call));
  s->query = query;
  s->requested_page = page;
  s->start_ms = g_get_monotonic_time() / 1000;
  s->cancellable = g_cancellable_new();

  const bool use_overlay =
      owner->root_overlay != nullptr &&
      gtk_widget_get_realized(GTK_WIDGET(owner->root_overlay));

  s->web_view = WEBKIT_WEB_VIEW(webkit_web_view_new());
  WebKitSettings* settings = webkit_web_view_get_settings(s->web_view);
  webkit_settings_set_enable_javascript(settings, TRUE);
  webkit_settings_set_auto_load_images(settings, FALSE);
  webkit_settings_set_enable_webgl(settings, use_overlay ? TRUE : FALSE);
  webkit_settings_set_enable_2d_canvas_acceleration(settings,
                                                    use_overlay ? TRUE : FALSE);
  webkit_settings_set_hardware_acceleration_policy(
      settings, use_overlay ? WEBKIT_HARDWARE_ACCELERATION_POLICY_ALWAYS
                            : WEBKIT_HARDWARE_ACCELERATION_POLICY_NEVER);
  webkit_settings_set_enable_write_console_messages_to_stdout(settings, FALSE);

  if (use_overlay) {
    gtk_widget_set_size_request(GTK_WIDGET(s->web_view), 480, 720);
    gtk_widget_set_halign(GTK_WIDGET(s->web_view), GTK_ALIGN_START);
    gtk_widget_set_valign(GTK_WIDGET(s->web_view), GTK_ALIGN_START);
    gtk_widget_set_opacity(GTK_WIDGET(s->web_view), 0.0);
    gtk_widget_set_sensitive(GTK_WIDGET(s->web_view), FALSE);
    gtk_widget_set_can_focus(GTK_WIDGET(s->web_view), FALSE);
    gtk_overlay_add_overlay(owner->root_overlay, GTK_WIDGET(s->web_view));
    gtk_overlay_set_overlay_pass_through(owner->root_overlay,
                                         GTK_WIDGET(s->web_view), TRUE);
  } else {
    s->window = gtk_offscreen_window_new();
    gtk_window_set_default_size(GTK_WINDOW(s->window), 480, 720);
    gtk_container_add(GTK_CONTAINER(s->window), GTK_WIDGET(s->web_view));
    gtk_widget_set_size_request(GTK_WIDGET(s->web_view), 480, 720);
  }

  g_signal_connect_data(s->web_view, "load-changed",
                        G_CALLBACK(OnFetchLoadChanged),
                        new std::weak_ptr<FetchSession>(s),
                        reinterpret_cast<GClosureNotify>(DestroyWeakSession),
                        static_cast<GConnectFlags>(0));
  g_signal_connect_data(s->web_view, "load-failed",
                        G_CALLBACK(OnFetchLoadFailed),
                        new std::weak_ptr<FetchSession>(s),
                        reinterpret_cast<GClosureNotify>(DestroyWeakSession),
                        static_cast<GConnectFlags>(0));
  g_signal_connect(s->web_view, "decide-policy",
                   G_CALLBACK(OnFetchDecidePolicy), nullptr);

  owner->active_fetch = s;

  s->timeout_id = g_timeout_add_full(
      G_PRIORITY_DEFAULT, kFetchTimeoutMs, OnFetchTimeout,
      new std::weak_ptr<FetchSession>(s), DestroyWeakSession);

  if (use_overlay) {
    gtk_widget_show(GTK_WIDGET(s->web_view));
  } else {
    gtk_widget_show_all(s->window);
  }
  std::string url = BuildCseUrl(query, page);
  webkit_web_view_load_uri(s->web_view, url.c_str());
}

void CompleteInteractive(InteractiveSession* s, int book_id) {
  if (!s || s->done) return;
  s->done = true;

  if (s->owner && s->owner->interactive == s) {
    s->owner->interactive = nullptr;
  }
  FlMethodCall* call = s->call;
  s->call = nullptr;
  GtkWidget* window = s->window;
  s->window = nullptr;
  s->web_view = nullptr;

  if (window) {
    gtk_widget_destroy(window);
  }
  if (call) {
    if (book_id > 0) {
      g_autoptr(FlValue) val = fl_value_new_int(book_id);
      fl_method_call_respond_success(call, val, nullptr);
    } else {
      fl_method_call_respond_success(call, nullptr, nullptr);
    }
    g_object_unref(call);
  }
  delete s;
}

gboolean OnInteractiveDelete(GtkWidget* /*widget*/, GdkEvent* /*event*/,
                             gpointer user_data) {
  CompleteInteractive(static_cast<InteractiveSession*>(user_data), 0);
  return TRUE;
}

gboolean OnInteractiveKeyPress(GtkWidget* /*widget*/, GdkEventKey* event,
                               gpointer user_data) {
  if (event && event->keyval == GDK_KEY_Escape) {
    CompleteInteractive(static_cast<InteractiveSession*>(user_data), 0);
    return TRUE;
  }
  return FALSE;
}

void OnInteractiveProgress(WebKitWebView* web_view, GParamSpec* /*pspec*/,
                           gpointer user_data) {
  auto* s = static_cast<InteractiveSession*>(user_data);
  if (!s || s->done || !s->progress) return;
  double p = webkit_web_view_get_estimated_load_progress(web_view);
  gtk_progress_bar_set_fraction(GTK_PROGRESS_BAR(s->progress), p);
  gtk_widget_set_visible(s->progress, p > 0.0 && p < 1.0);
}

gboolean OnInteractiveDecidePolicy(WebKitWebView* web_view,
                                   WebKitPolicyDecision* decision,
                                   WebKitPolicyDecisionType decision_type,
                                   gpointer user_data) {
  auto* s = static_cast<InteractiveSession*>(user_data);
  if (!s || s->done) return FALSE;
  if (decision_type != WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION &&
      decision_type != WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
    return FALSE;
  }
  WebKitNavigationPolicyDecision* nav =
      WEBKIT_NAVIGATION_POLICY_DECISION(decision);
  WebKitNavigationAction* action =
      webkit_navigation_policy_decision_get_navigation_action(nav);
  WebKitURIRequest* request = webkit_navigation_action_get_request(action);
  const char* uri = request ? webkit_uri_request_get_uri(request) : nullptr;
  if (!uri) return FALSE;

  int book_id = ExtractWebsiteBookIdFromUri(uri);
  if (book_id > 0) {
    webkit_policy_decision_ignore(decision);
    CompleteInteractive(s, book_id);
    return TRUE;
  }
  if (decision_type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
    webkit_policy_decision_ignore(decision);
    webkit_web_view_load_uri(web_view, uri);
    return TRUE;
  }
  return FALSE;
}

void OpenInteractive(CsePluginState* owner, FlMethodCall* call,
                     const std::string& query) {
  if (owner->interactive) {
    fl_method_call_respond_error(call, "busy", "官网搜索页面已打开", nullptr,
                                 nullptr);
    return;
  }

  auto* s = new InteractiveSession();
  s->owner = owner;
  s->call = FL_METHOD_CALL(g_object_ref(call));
  owner->interactive = s;

  s->window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
  GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  gtk_widget_show(GTK_WIDGET(header_bar));
  gtk_header_bar_set_title(header_bar, "官网搜索");
  gtk_header_bar_set_show_close_button(header_bar, TRUE);
  gtk_window_set_titlebar(GTK_WINDOW(s->window), GTK_WIDGET(header_bar));
  gtk_window_set_default_size(GTK_WINDOW(s->window), 560, 760);
  if (owner->parent_window) {
    gtk_window_set_transient_for(GTK_WINDOW(s->window), owner->parent_window);
    gtk_window_set_position(GTK_WINDOW(s->window),
                            GTK_WIN_POS_CENTER_ON_PARENT);
  }

  GtkWidget* vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_container_add(GTK_CONTAINER(s->window), vbox);

  s->progress = gtk_progress_bar_new();
  gtk_box_pack_start(GTK_BOX(vbox), s->progress, FALSE, FALSE, 0);

  s->web_view = WEBKIT_WEB_VIEW(webkit_web_view_new());
  WebKitSettings* settings = webkit_web_view_get_settings(s->web_view);
  webkit_settings_set_enable_javascript(settings, TRUE);
  webkit_settings_set_auto_load_images(settings, TRUE);
  webkit_settings_set_enable_webgl(settings, TRUE);
  webkit_settings_set_enable_2d_canvas_acceleration(settings, TRUE);
  webkit_settings_set_hardware_acceleration_policy(
      settings, WEBKIT_HARDWARE_ACCELERATION_POLICY_ALWAYS);
  webkit_settings_set_enable_write_console_messages_to_stdout(settings, FALSE);

  gtk_box_pack_start(GTK_BOX(vbox), GTK_WIDGET(s->web_view), TRUE, TRUE, 0);

  g_signal_connect(s->window, "delete-event",
                   G_CALLBACK(OnInteractiveDelete), s);
  g_signal_connect(s->window, "key-press-event",
                   G_CALLBACK(OnInteractiveKeyPress), s);
  g_signal_connect(s->web_view, "notify::estimated-load-progress",
                   G_CALLBACK(OnInteractiveProgress), s);
  g_signal_connect(s->web_view, "decide-policy",
                   G_CALLBACK(OnInteractiveDecidePolicy), s);

  gtk_widget_show_all(s->window);
  gtk_widget_hide(s->progress);
  std::string url = BuildCseUrl(query, 1);
  webkit_web_view_load_uri(s->web_view, url.c_str());
}

void HandleCseMethodCall(FlMethodChannel* /*channel*/, FlMethodCall* call,
                         gpointer user_data) {
  auto* state = static_cast<CsePluginState*>(user_data);
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);

  if (strcmp(method, "fetch") == 0) {
    std::string query;
    int page = 1;
    if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* qv = fl_value_lookup_string(args, "query");
      if (qv && fl_value_get_type(qv) == FL_VALUE_TYPE_STRING) {
        query = Trim(fl_value_get_string(qv));
      }
      FlValue* pv = fl_value_lookup_string(args, "page");
      if (pv && fl_value_get_type(pv) == FL_VALUE_TYPE_INT) {
        page = static_cast<int>(fl_value_get_int(pv));
        if (page < 1) page = 1;
      }
    }
    if (query.empty()) {
      g_autoptr(FlValue) empty = MakeEmptyPayload("ok");
      fl_value_set_string_take(empty, "currentPage", fl_value_new_int(1));
      fl_method_call_respond_success(call, empty, nullptr);
      return;
    }
    StartFetch(state, call, query, page);
    return;
  }

  if (strcmp(method, "openInteractive") == 0) {
    std::string query;
    if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* qv = fl_value_lookup_string(args, "query");
      if (qv && fl_value_get_type(qv) == FL_VALUE_TYPE_STRING) {
        query = Trim(fl_value_get_string(qv));
      }
    }
    OpenInteractive(state, call, query);
    return;
  }

  fl_method_call_respond_not_implemented(call, nullptr);
}

void DestroyCseState(gpointer data) {
  auto* state = static_cast<CsePluginState*>(data);
  if (state->active_fetch) {
    CompleteFetch(state->active_fetch, MakeEmptyPayload("detached"));
  }
  if (state->interactive) {
    CompleteInteractive(state->interactive, 0);
  }
  g_clear_object(&state->channel);
  delete state;
}

}  // namespace

void linovelib_cse_linux_register(FlPluginRegistrar* registrar,
                                  GtkWindow* parent_window,
                                  GtkOverlay* root_overlay) {
  EnsureCookieStorageConfigured();

  auto* state = new CsePluginState();
  state->parent_window = parent_window;
  state->root_overlay = root_overlay;

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  state->channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar), kCseChannel,
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(state->channel, HandleCseMethodCall,
                                            state, DestroyCseState);
}
