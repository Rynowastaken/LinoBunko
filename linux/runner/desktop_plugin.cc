#include "desktop_plugin.h"

#include <gdk-pixbuf/gdk-pixbuf.h>
#include <gio/gio.h>
#include <glib/gstdio.h>
#include <iconv.h>
#include <sys/stat.h>

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <map>
#include <set>
#include <string>
#include <vector>

#include "linovelib_cse_linux.h"

namespace {

constexpr char kLocalToolsChannel[] = "org.mewx.wenku8/local_tools";
constexpr char kBookDocumentsChannel[] = "org.mewx.wenku8/book_documents";
constexpr char kWindowControlsChannel[] = "org.mewx.wenku8/window_controls";
constexpr gsize kMaxBackupBytes = 64 * 1024 * 1024;
constexpr int64_t kMaxLinkedTextBytes = 128 * 1024 * 1024;
constexpr size_t kLinkedChunkBytes = 65536;

struct LinkedLease {
  std::string path;
  int64_t size = 0;
  int64_t modified = 0;
};

struct DesktopChannelState {
  GtkWindow* parent_window = nullptr;
  FlMethodChannel* local_tools = nullptr;
  FlMethodChannel* book_documents = nullptr;
  FlMethodChannel* window_controls = nullptr;
  std::map<std::string, LinkedLease> leases;
  std::set<std::string> owned_temp_paths;
  gint last_button = 1;
  gint last_x_root = 0;
  gint last_y_root = 0;
  guint32 last_time = GDK_CURRENT_TIME;
};

void AddPatternFilter(GtkFileChooser* chooser, const char* name,
                      const std::vector<const char*>& patterns) {
  GtkFileFilter* filter = gtk_file_filter_new();
  gtk_file_filter_set_name(filter, name);
  for (const char* pattern : patterns) {
    gtk_file_filter_add_pattern(filter, pattern);
  }
  gtk_file_chooser_add_filter(chooser, filter);
}

std::string BasenameUtf8(const char* path) {
  if (!path) return {};
  g_autofree gchar* base = g_path_get_basename(path);
  g_autofree gchar* utf8 =
      g_filename_to_utf8(base, -1, nullptr, nullptr, nullptr);
  return utf8 ? std::string(utf8) : std::string(base);
}

FlValue* MakeSelectionMap(const char* raw_path) {
  g_autofree gchar* utf8_path =
      g_filename_to_utf8(raw_path, -1, nullptr, nullptr, nullptr);
  const char* path = utf8_path ? utf8_path : raw_path;
  std::string name = BasenameUtf8(raw_path);
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "name", fl_value_new_string(name.c_str()));
  fl_value_set_string_take(map, "path", fl_value_new_string(path));
  return map;
}

std::vector<std::string> RunFileChooser(GtkWindow* parent, const char* title,
                                        GtkFileChooserAction action,
                                        bool multiple,
                                        const char* suggested_name,
                                        const char* initial_dir,
                                        const char* filter_name,
                                        const std::vector<const char*>& patterns,
                                        bool include_all_filter) {
  const char* accept_label =
      action == GTK_FILE_CHOOSER_ACTION_SAVE ? "保存" : "选择";
  GtkFileChooserNative* native = gtk_file_chooser_native_new(
      title, parent, action, accept_label, "取消");
  GtkFileChooser* chooser = GTK_FILE_CHOOSER(native);
  gtk_file_chooser_set_select_multiple(chooser, multiple ? TRUE : FALSE);
  if (action == GTK_FILE_CHOOSER_ACTION_SAVE) {
    gtk_file_chooser_set_do_overwrite_confirmation(chooser, TRUE);
    if (suggested_name && *suggested_name) {
      gtk_file_chooser_set_current_name(chooser, suggested_name);
    }
  }
  if (initial_dir && *initial_dir &&
      g_file_test(initial_dir, G_FILE_TEST_IS_DIR)) {
    gtk_file_chooser_set_current_folder(chooser, initial_dir);
  }
  if (filter_name && !patterns.empty()) {
    AddPatternFilter(chooser, filter_name, patterns);
  }
  if (include_all_filter) {
    AddPatternFilter(chooser, "所有文件", {"*"});
  }

  std::vector<std::string> out;
  if (gtk_native_dialog_run(GTK_NATIVE_DIALOG(native)) == GTK_RESPONSE_ACCEPT) {
    if (multiple) {
      GSList* list = gtk_file_chooser_get_filenames(chooser);
      for (GSList* it = list; it != nullptr; it = it->next) {
        if (it->data) {
          out.emplace_back(static_cast<const char*>(it->data));
          g_free(it->data);
        }
      }
      g_slist_free(list);
    } else {
      g_autofree gchar* single = gtk_file_chooser_get_filename(chooser);
      if (single) out.emplace_back(single);
    }
  }
  g_object_unref(native);
  return out;
}

std::string DecodeZipNameBytes(const uint8_t* data, size_t len) {
  const char* raw = reinterpret_cast<const char*>(data);
  if (len == 0) return {};
  if (g_utf8_validate(raw, static_cast<gssize>(len), nullptr)) {
    return std::string(raw, len);
  }
  for (const char* charset : {"GB18030", "BIG5", "SHIFT_JIS", "ISO-8859-1"}) {
    g_autofree gchar* converted = g_convert(
        raw, static_cast<gssize>(len), "UTF-8", charset, nullptr, nullptr,
        nullptr);
    if (converted && g_utf8_validate(converted, -1, nullptr)) {
      return std::string(converted);
    }
  }
  g_autofree gchar* safe = g_utf8_make_valid(raw, static_cast<gssize>(len));
  return safe ? std::string(safe) : std::string();
}

void HandleSaveImage(DesktopChannelState* state, FlMethodCall* call,
                     FlValue* args) {
  if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    fl_method_call_respond_error(call, "invalid_args", "缺少图片数据", nullptr,
                                 nullptr);
    return;
  }
  FlValue* bytes_val = fl_value_lookup_string(args, "bytes");
  FlValue* name_val = fl_value_lookup_string(args, "name");
  if (!bytes_val || fl_value_get_type(bytes_val) != FL_VALUE_TYPE_UINT8_LIST) {
    fl_method_call_respond_error(call, "invalid_args", "缺少图片字节", nullptr,
                                 nullptr);
    return;
  }
  const uint8_t* ptr = fl_value_get_uint8_list(bytes_val);
  size_t len = fl_value_get_length(bytes_val);

  std::string name =
      name_val && fl_value_get_type(name_val) == FL_VALUE_TYPE_STRING
          ? fl_value_get_string(name_val)
          : "illustration.png";
  std::string lower_name = name;
  std::transform(lower_name.begin(), lower_name.end(), lower_name.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  auto ends_with = [&](const char* ext) {
    const size_t elen = strlen(ext);
    return lower_name.size() >= elen &&
           lower_name.compare(lower_name.size() - elen, elen, ext) == 0;
  };
  if (!ends_with(".png") && !ends_with(".jpg") && !ends_with(".jpeg") &&
      !ends_with(".webp")) {
    if (len >= 3 && ptr[0] == 0xFF && ptr[1] == 0xD8 && ptr[2] == 0xFF) {
      name += ".jpg";
    } else if (len >= 12 && memcmp(ptr, "RIFF", 4) == 0 &&
               memcmp(ptr + 8, "WEBP", 4) == 0) {
      name += ".webp";
    } else {
      name += ".png";
    }
  }

  const char* pictures_dir = g_get_user_special_dir(G_USER_DIRECTORY_PICTURES);
  auto chosen = RunFileChooser(
      state->parent_window, "保存图片", GTK_FILE_CHOOSER_ACTION_SAVE, false,
      name.c_str(), pictures_dir, "图片文件",
      {"*.png", "*.jpg", "*.jpeg", "*.webp"}, true);
  if (chosen.empty()) {
    g_autoptr(FlValue) res = fl_value_new_bool(FALSE);
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }

  g_autoptr(GError) error = nullptr;
  if (!g_file_set_contents(chosen[0].c_str(),
                           reinterpret_cast<const gchar*>(ptr),
                           static_cast<gssize>(len), &error)) {
    fl_method_call_respond_error(
        call, "write_failed", error ? error->message : "图片保存失败", nullptr,
        nullptr);
    return;
  }
  g_autoptr(FlValue) res = fl_value_new_bool(TRUE);
  fl_method_call_respond_success(call, res, nullptr);
}

std::string LookupStringArg(FlValue* args, const char* key) {
  if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) return {};
  FlValue* val = fl_value_lookup_string(args, key);
  if (!val || fl_value_get_type(val) != FL_VALUE_TYPE_STRING) return {};
  return fl_value_get_string(val);
}

bool StatRegularFile(const std::string& path, int64_t* size_out,
                     int64_t* modified_out) {
  if (path.empty()) return false;
  struct stat st {};
  if (stat(path.c_str(), &st) != 0 || !S_ISREG(st.st_mode)) return false;
  if (size_out) *size_out = static_cast<int64_t>(st.st_size);
  if (modified_out) {
    *modified_out = static_cast<int64_t>(st.st_mtim.tv_sec) * 1000LL +
                    static_cast<int64_t>(st.st_mtim.tv_nsec) / 1000000LL;
  }
  return true;
}

std::string NormalizeEncodingName(const std::string& raw) {
  std::string lower;
  lower.reserve(raw.size());
  for (unsigned char c : raw) {
    if (c == '-' || c == '_') continue;
    lower.push_back(static_cast<char>(std::tolower(c)));
  }
  if (lower.empty() || lower == "auto") return "auto";
  if (lower == "utf8") return "UTF-8";
  if (lower == "gbk" || lower == "gb2312" || lower == "gb18030") {
    return "GB18030";
  }
  if (lower == "big5" || lower == "big5hkscs") return "BIG5";
  if (lower == "shiftjis" || lower == "sjis" || lower == "cp932") {
    return "SHIFT_JIS";
  }
  if (lower == "utf16le") return "UTF-16LE";
  if (lower == "utf16be") return "UTF-16BE";
  if (lower == "utf16") return "UTF-16";
  if (lower == "eucjp") return "EUC-JP";
  if (lower == "euckr") return "EUC-KR";
  if (lower == "iso88591" || lower == "latin1") return "ISO-8859-1";
  return raw;
}

bool TryConvertSample(const char* from_encoding, const uint8_t* sample,
                      size_t len, bool is_full_file) {
  iconv_t cd = iconv_open("UTF-16LE", from_encoding);
  if (cd == reinterpret_cast<iconv_t>(-1)) return false;
  std::vector<char> out_buf(std::max<size_t>(256, len * 4));
  char* in_ptr = const_cast<char*>(reinterpret_cast<const char*>(sample));
  size_t in_left = len;
  char* out_ptr = out_buf.data();
  size_t out_left = out_buf.size();
  const size_t rc = iconv(cd, &in_ptr, &in_left, &out_ptr, &out_left);
  const int err = errno;
  iconv_close(cd);
  if (rc != static_cast<size_t>(-1)) return true;
  return !is_full_file && err == EINVAL;
}

std::string ResolveTextEncoding(const std::string& requested,
                                const uint8_t* sample, size_t len,
                                bool is_full_file) {
  const std::string norm = NormalizeEncodingName(requested);
  if (norm != "auto") return norm;
  if (len >= 3 && sample[0] == 0xEF && sample[1] == 0xBB && sample[2] == 0xBF) {
    return "UTF-8";
  }
  if (len >= 2 && sample[0] == 0xFF && sample[1] == 0xFE) {
    return "UTF-16LE";
  }
  if (len >= 2 && sample[0] == 0xFE && sample[1] == 0xFF) {
    return "UTF-16BE";
  }
  for (const char* candidate :
       {"UTF-8", "GB18030", "BIG5", "SHIFT_JIS", "EUC-KR", "ISO-8859-1"}) {
    if (TryConvertSample(candidate, sample, len, is_full_file)) {
      return candidate;
    }
  }
  return "UTF-8";
}

bool ConvertChunkToUtf8(const std::string& encoding, const uint8_t* data,
                        size_t len, bool eof, std::vector<uint8_t>* utf8_out,
                        size_t* consumed_out) {
  iconv_t cd = iconv_open("UTF-16LE", encoding.c_str());
  if (cd == reinterpret_cast<iconv_t>(-1)) return false;

  std::vector<uint16_t> units(32768);
  char* in_ptr = const_cast<char*>(reinterpret_cast<const char*>(data));
  size_t in_left = len;
  char* out_ptr = reinterpret_cast<char*>(units.data());
  size_t out_left = units.size() * sizeof(uint16_t);
  const size_t rc = iconv(cd, &in_ptr, &in_left, &out_ptr, &out_left);
  const int err = errno;
  iconv_close(cd);

  const size_t consumed = len - in_left;
  const size_t produced_bytes = units.size() * sizeof(uint16_t) - out_left;
  const size_t produced_units = produced_bytes / sizeof(uint16_t);
  if (consumed == 0 || produced_units == 0) {
    return false;
  }
  if (rc == static_cast<size_t>(-1) && err != E2BIG &&
      !(err == EINVAL && !eof)) {
    return false;
  }

  g_autoptr(GError) conv_err = nullptr;
  glong utf8_len = 0;
  g_autofree gchar* utf8 = g_utf16_to_utf8(
      units.data(), static_cast<glong>(produced_units), nullptr, &utf8_len,
      &conv_err);
  if (!utf8 || utf8_len <= 0) return false;
  utf8_out->assign(reinterpret_cast<const uint8_t*>(utf8),
                   reinterpret_cast<const uint8_t*>(utf8) + utf8_len);
  *consumed_out = consumed;
  return true;
}

std::string DesktopTempDir(const char* leaf) {
  std::string dir = std::string(g_get_user_cache_dir()) + "/wenku8_flutter/" +
                    (leaf ? leaf : "staging");
  g_mkdir_with_parents(dir.c_str(), 0700);
  return dir;
}

bool ValidateExpectedFile(FlValue* args, std::string* path_out,
                          int64_t* size_out, int64_t* modified_out,
                          FlMethodCall* call) {
  const std::string ref = LookupStringArg(args, "reference");
  int64_t actual_size = 0, actual_mod = 0;
  if (!StatRegularFile(ref, &actual_size, &actual_mod) || actual_size <= 0 ||
      actual_size > kMaxLinkedTextBytes) {
    fl_method_call_respond_error(
        call, "linked_missing", "找不到原文件或无法读取，请重新定位原文件",
        nullptr, nullptr);
    return false;
  }
  if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    FlValue* esize = fl_value_lookup_string(args, "size");
    FlValue* emod = fl_value_lookup_string(args, "modified");
    if (esize && fl_value_get_type(esize) == FL_VALUE_TYPE_INT &&
        fl_value_get_int(esize) != actual_size) {
      fl_method_call_respond_error(
          call, "linked_changed", "原文件已变化，请重新定位原文件", nullptr,
          nullptr);
      return false;
    }
    if (emod && fl_value_get_type(emod) == FL_VALUE_TYPE_INT &&
        fl_value_get_int(emod) != actual_mod) {
      fl_method_call_respond_error(
          call, "linked_changed", "原文件已变化，请重新定位原文件", nullptr,
          nullptr);
      return false;
    }
  }
  *path_out = ref;
  *size_out = actual_size;
  *modified_out = actual_mod;
  return true;
}

void HandleLocalToolsCall(FlMethodChannel* /*channel*/, FlMethodCall* call,
                          gpointer user_data) {
  auto* state = static_cast<DesktopChannelState*>(user_data);
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);

  if (strcmp(method, "exportBackup") == 0) {
    if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
      fl_method_call_respond_error(call, "invalid_args", "缺少备份内容",
                                   nullptr, nullptr);
      return;
    }
    FlValue* text_val = fl_value_lookup_string(args, "text");
    FlValue* name_val = fl_value_lookup_string(args, "name");
    if (!text_val || fl_value_get_type(text_val) != FL_VALUE_TYPE_STRING) {
      fl_method_call_respond_error(call, "invalid_args", "缺少备份文本",
                                   nullptr, nullptr);
      return;
    }
    const char* name =
        name_val && fl_value_get_type(name_val) == FL_VALUE_TYPE_STRING
            ? fl_value_get_string(name_val)
            : "wenku8-backup.json";
    auto chosen = RunFileChooser(
        state->parent_window, "导出备份", GTK_FILE_CHOOSER_ACTION_SAVE, false,
        name, g_get_user_special_dir(G_USER_DIRECTORY_DOCUMENTS), "JSON 备份",
        {"*.json"}, true);
    if (chosen.empty()) {
      g_autoptr(FlValue) res = fl_value_new_bool(FALSE);
      fl_method_call_respond_success(call, res, nullptr);
      return;
    }
    const char* text = fl_value_get_string(text_val);
    g_autoptr(GError) error = nullptr;
    if (!g_file_set_contents(chosen[0].c_str(), text, -1, &error)) {
      fl_method_call_respond_error(
          call, "write_failed", error ? error->message : "无法写入备份文件",
          nullptr, nullptr);
      return;
    }
    g_autoptr(FlValue) res = fl_value_new_bool(TRUE);
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }

  if (strcmp(method, "importBackup") == 0) {
    auto chosen = RunFileChooser(
        state->parent_window, "选择备份文件", GTK_FILE_CHOOSER_ACTION_OPEN,
        false, nullptr, g_get_user_special_dir(G_USER_DIRECTORY_DOCUMENTS),
        "JSON 备份", {"*.json"}, true);
    if (chosen.empty()) {
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    g_autofree gchar* contents = nullptr;
    gsize length = 0;
    g_autoptr(GError) error = nullptr;
    if (!g_file_get_contents(chosen[0].c_str(), &contents, &length, &error)) {
      fl_method_call_respond_error(
          call, "read_failed", error ? error->message : "无法读取备份文件",
          nullptr, nullptr);
      return;
    }
    if (length > kMaxBackupBytes ||
        !g_utf8_validate(contents, static_cast<gssize>(length), nullptr)) {
      fl_method_call_respond_error(call, "invalid_backup",
                                   "备份文件过大或不是有效的 UTF-8 文本",
                                   nullptr, nullptr);
      return;
    }
    g_autoptr(FlValue) res = fl_value_new_string(contents);
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }

  if (strcmp(method, "shareText") == 0) {
    if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* text_val = fl_value_lookup_string(args, "text");
      if (text_val && fl_value_get_type(text_val) == FL_VALUE_TYPE_STRING) {
        GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
        gtk_clipboard_set_text(clipboard, fl_value_get_string(text_val), -1);
      }
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (strcmp(method, "shareImage") == 0) {
    if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* bytes_val = fl_value_lookup_string(args, "bytes");
      if (bytes_val &&
          fl_value_get_type(bytes_val) == FL_VALUE_TYPE_UINT8_LIST) {
        GdkPixbufLoader* loader = gdk_pixbuf_loader_new();
        g_autoptr(GError) error = nullptr;
        if (gdk_pixbuf_loader_write(loader, fl_value_get_uint8_list(bytes_val),
                                    fl_value_get_length(bytes_val), &error) &&
            gdk_pixbuf_loader_close(loader, nullptr)) {
          GdkPixbuf* pixbuf = gdk_pixbuf_loader_get_pixbuf(loader);
          if (pixbuf) {
            GtkClipboard* clipboard =
                gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
            gtk_clipboard_set_image(clipboard, pixbuf);
          }
        }
        g_object_unref(loader);
      }
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (strcmp(method, "saveBookImage") == 0 ||
      strcmp(method, "saveImageToGallery") == 0 ||
      strcmp(method, "exportImage") == 0) {
    HandleSaveImage(state, call, args);
    return;
  }

  if (strcmp(method, "keepScreenOn") == 0 ||
      strcmp(method, "importLegacyData") == 0) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(call, nullptr);
}

void HandleBookDocumentsCall(FlMethodChannel* /*channel*/, FlMethodCall* call,
                             gpointer user_data) {
  auto* state = static_cast<DesktopChannelState*>(user_data);
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);

  static const std::vector<const char*> kBookPatterns = {
      "*.txt", "*.TXT", "*.epub", "*.EPUB", "*.mobi", "*.azw",  "*.azw3",
      "*.prc", "*.zip", "*.ZIP",  "*.html", "*.htm",  "*.xhtml", "*.md",
      "*.markdown", "*.fb2", "*.docx", "*.rtf",
  };

  if (strcmp(method, "pendingBookOpen") == 0 ||
      strcmp(method, "scanFolderInfo") == 0 ||
      strcmp(method, "scanFormats") == 0 ||
      strcmp(method, "finishBookScan") == 0 ||
      strcmp(method, "markScanBook") == 0 ||
      strcmp(method, "finishBookOpen") == 0 ||
      strcmp(method, "releaseLinkedText") == 0) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (strcmp(method, "releaseBooks") == 0) {
    if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* paths_val = fl_value_lookup_string(args, "paths");
      if (paths_val && fl_value_get_type(paths_val) == FL_VALUE_TYPE_LIST) {
        const size_t n = fl_value_get_length(paths_val);
        for (size_t i = 0; i < n; i++) {
          FlValue* item = fl_value_get_list_value(paths_val, i);
          if (item && fl_value_get_type(item) == FL_VALUE_TYPE_STRING) {
            const std::string p = fl_value_get_string(item);
            if (state->owned_temp_paths.erase(p) > 0) {
              g_unlink(p.c_str());
            }
          }
        }
      }
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (strcmp(method, "pickBook") == 0) {
    auto chosen = RunFileChooser(
        state->parent_window, "选择书籍文件", GTK_FILE_CHOOSER_ACTION_OPEN,
        false, nullptr, g_get_home_dir(), "支持的小说与压缩包", kBookPatterns,
        true);
    if (chosen.empty()) {
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    g_autoptr(FlValue) map = MakeSelectionMap(chosen[0].c_str());
    fl_method_call_respond_success(call, map, nullptr);
    return;
  }

  if (strcmp(method, "pickBooks") == 0) {
    bool link_originals = false;
    if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* link_val = fl_value_lookup_string(args, "linkOriginals");
      if (link_val && fl_value_get_type(link_val) == FL_VALUE_TYPE_BOOL) {
        link_originals = fl_value_get_bool(link_val) == TRUE;
      }
    }
    auto chosen = RunFileChooser(
        state->parent_window, "选择要导入的书籍", GTK_FILE_CHOOSER_ACTION_OPEN,
        true, nullptr, g_get_home_dir(), "支持的小说与压缩包", kBookPatterns,
        true);
    g_autoptr(FlValue) list = fl_value_new_list();
    for (const auto& path : chosen) {
      if (link_originals) {
        g_autofree gchar* utf8_path =
            g_filename_to_utf8(path.c_str(), -1, nullptr, nullptr, nullptr);
        const char* ref = utf8_path ? utf8_path : path.c_str();
        std::string name = BasenameUtf8(path.c_str());
        FlValue* map = fl_value_new_map();
        fl_value_set_string_take(map, "name", fl_value_new_string(name.c_str()));
        fl_value_set_string_take(map, "reference", fl_value_new_string(ref));
        fl_value_append_take(list, map);
      } else {
        fl_value_append_take(list, MakeSelectionMap(path.c_str()));
      }
    }
    fl_method_call_respond_success(call, list, nullptr);
    return;
  }

  if (strcmp(method, "pickDirectory") == 0) {
    auto chosen = RunFileChooser(
        state->parent_window, "选择要扫描的文件夹",
        GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER, false, nullptr, g_get_home_dir(),
        nullptr, {}, false);
    if (chosen.empty()) {
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    g_autoptr(FlValue) map = MakeSelectionMap(chosen[0].c_str());
    fl_method_call_respond_success(call, map, nullptr);
    return;
  }

  if (strcmp(method, "pickTextReference") == 0 ||
      strcmp(method, "pickOriginalReference") == 0) {
    const bool text_only = strcmp(method, "pickTextReference") == 0;
    auto chosen = RunFileChooser(
        state->parent_window, text_only ? "重新定位 TXT 原文件" : "重新定位原文件",
        GTK_FILE_CHOOSER_ACTION_OPEN, false, nullptr, g_get_home_dir(),
        text_only ? "TXT 文本" : "支持的小说与压缩包",
        text_only ? std::vector<const char*>{"*.txt", "*.TXT"} : kBookPatterns,
        true);
    if (chosen.empty()) {
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    g_autofree gchar* utf8_path =
        g_filename_to_utf8(chosen[0].c_str(), -1, nullptr, nullptr, nullptr);
    const char* ref = utf8_path ? utf8_path : chosen[0].c_str();
    std::string name = BasenameUtf8(chosen[0].c_str());
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(map, "name", fl_value_new_string(name.c_str()));
    fl_value_set_string_take(map, "reference", fl_value_new_string(ref));
    fl_method_call_respond_success(call, map, nullptr);
    return;
  }

  if (strcmp(method, "pickImage") == 0) {
    auto chosen = RunFileChooser(
        state->parent_window, "选择图片", GTK_FILE_CHOOSER_ACTION_OPEN, false,
        nullptr, g_get_user_special_dir(G_USER_DIRECTORY_PICTURES), "图片文件",
        {"*.png", "*.jpg", "*.jpeg", "*.webp"}, true);
    if (chosen.empty()) {
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    g_autoptr(FlValue) map = MakeSelectionMap(chosen[0].c_str());
    fl_method_call_respond_success(call, map, nullptr);
    return;
  }

  if (strcmp(method, "pickFont") == 0) {
    auto chosen = RunFileChooser(
        state->parent_window, "选择字体文件", GTK_FILE_CHOOSER_ACTION_OPEN,
        false, nullptr, g_get_home_dir(), "字体文件",
        {"*.ttf", "*.otf", "*.ttc", "*.woff2"}, true);
    if (chosen.empty()) {
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    g_autoptr(FlValue) map = MakeSelectionMap(chosen[0].c_str());
    fl_method_call_respond_success(call, map, nullptr);
    return;
  }

  if (strcmp(method, "pickDictionaryFiles") == 0) {
    auto chosen = RunFileChooser(
        state->parent_window, "选择词典文件", GTK_FILE_CHOOSER_ACTION_OPEN,
        true, nullptr, g_get_home_dir(), "词典文件",
        {"*.mdx", "*.mdd", "*.ifo", "*.idx", "*.dict", "*.dz", "*.json"}, true);
    g_autoptr(FlValue) list = fl_value_new_list();
    for (const auto& path : chosen) {
      fl_value_append_take(list, MakeSelectionMap(path.c_str()));
    }
    fl_method_call_respond_success(call, list, nullptr);
    return;
  }

  if (strcmp(method, "decodeBookNames") == 0) {
    g_autoptr(FlValue) decoded = fl_value_new_list();
    if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* names_val = fl_value_lookup_string(args, "names");
      if (names_val && fl_value_get_type(names_val) == FL_VALUE_TYPE_LIST) {
        size_t n = fl_value_get_length(names_val);
        for (size_t i = 0; i < n; i++) {
          FlValue* item = fl_value_get_list_value(names_val, i);
          if (item && fl_value_get_type(item) == FL_VALUE_TYPE_UINT8_LIST) {
            std::string str = DecodeZipNameBytes(fl_value_get_uint8_list(item),
                                                 fl_value_get_length(item));
            fl_value_append_take(decoded, fl_value_new_string(str.c_str()));
          } else {
            fl_value_append_take(decoded, fl_value_new_string(""));
          }
        }
      }
    }
    fl_method_call_respond_success(call, decoded, nullptr);
    return;
  }

  if (strcmp(method, "decodeText") == 0 ||
      strcmp(method, "decodeTextFile") == 0) {
    const std::string path = LookupStringArg(args, "path");
    const std::string enc_arg = LookupStringArg(args, "encoding");
    int64_t size = 0, modified = 0;
    if (!StatRegularFile(path, &size, &modified) || size > kMaxLinkedTextBytes) {
      fl_method_call_respond_error(call, "read_failed", "无法读取文本文件",
                                   nullptr, nullptr);
      return;
    }
    FILE* f = fopen(path.c_str(), "rb");
    if (!f) {
      fl_method_call_respond_error(call, "read_failed", "无法打开文本文件",
                                   nullptr, nullptr);
      return;
    }
    std::vector<uint8_t> sample(std::min<size_t>(kLinkedChunkBytes, static_cast<size_t>(size)));
    size_t sample_read = sample.empty()
                             ? 0
                             : fread(sample.data(), 1, sample.size(), f);
    const std::string encoding = ResolveTextEncoding(
        enc_arg.empty() ? "auto" : enc_arg, sample.data(), sample_read,
        sample_read == static_cast<size_t>(size));

    std::string decoded_all;
    std::ofstream out_stream;
    std::string temp_path;
    const bool to_file = strcmp(method, "decodeTextFile") == 0;
    if (to_file) {
      g_autofree gchar* uuid = g_uuid_string_random();
      temp_path = DesktopTempDir("decoded") + "/" + uuid + ".txt";
      out_stream.open(temp_path, std::ios::binary);
      if (!out_stream.is_open()) {
        fclose(f);
        fl_method_call_respond_error(call, "write_failed", "无法创建临时文本",
                                     nullptr, nullptr);
        return;
      }
    }

    if (size > 0) {
      fseeko(f, 0, SEEK_SET);
      std::vector<uint8_t> buf(kLinkedChunkBytes);
      size_t carry = 0;
      int64_t total_read = 0;
      while (true) {
        const size_t n = fread(buf.data() + carry, 1,
                               buf.size() - carry, f);
        total_read += static_cast<int64_t>(n);
        const size_t avail = carry + n;
        if (avail == 0) break;
        const bool eof = (n == 0 && total_read >= size) || feof(f) != 0;
        std::vector<uint8_t> utf8_out;
        size_t consumed = 0;
        if (!ConvertChunkToUtf8(encoding, buf.data(), avail, eof, &utf8_out,
                                &consumed)) {
          fclose(f);
          if (to_file) {
            out_stream.close();
            g_unlink(temp_path.c_str());
          }
          fl_method_call_respond_error(
              call, "text_encoding",
              "文字编码无法识别，请在设置或导入时指定正确编码", nullptr,
              nullptr);
          return;
        }
        if (to_file) {
          out_stream.write(reinterpret_cast<const char*>(utf8_out.data()),
                           static_cast<std::streamsize>(utf8_out.size()));
        } else {
          decoded_all.append(reinterpret_cast<const char*>(utf8_out.data()),
                             utf8_out.size());
        }
        carry = avail - consumed;
        if (carry > 0) {
          memmove(buf.data(), buf.data() + consumed, carry);
        }
        if (eof && carry == 0) break;
      }
    }
    fclose(f);
    if (to_file) {
      out_stream.close();
      state->owned_temp_paths.insert(temp_path);
      g_autoptr(FlValue) res = fl_value_new_string(temp_path.c_str());
      fl_method_call_respond_success(call, res, nullptr);
    } else {
      g_autoptr(FlValue) res = fl_value_new_string(decoded_all.c_str());
      fl_method_call_respond_success(call, res, nullptr);
    }
    return;
  }

  if (strcmp(method, "stagedTextReference") == 0) {
    const std::string path = LookupStringArg(args, "path");
    int64_t size = 0, modified = 0;
    if (!StatRegularFile(path, &size, &modified)) {
      fl_method_call_respond_error(call, "read_failed", "找不到原文本文件",
                                   nullptr, nullptr);
      return;
    }
    g_autofree gchar* utf8_path =
        g_filename_to_utf8(path.c_str(), -1, nullptr, nullptr, nullptr);
    g_autoptr(FlValue) res =
        fl_value_new_string(utf8_path ? utf8_path : path.c_str());
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }

  if (strcmp(method, "stageLinkedDocument") == 0) {
    const std::string ref = LookupStringArg(args, "reference");
    int64_t size = 0, modified = 0;
    if (!StatRegularFile(ref, &size, &modified)) {
      fl_method_call_respond_error(call, "linked_missing", "找不到原文件",
                                   nullptr, nullptr);
      return;
    }
    const std::string name = BasenameUtf8(ref.c_str());
    g_autofree gchar* uuid = g_uuid_string_random();
    const std::string dest = DesktopTempDir("staged") + "/" + uuid + "_" + name;
    g_autoptr(GFile) src_file = g_file_new_for_path(ref.c_str());
    g_autoptr(GFile) dst_file = g_file_new_for_path(dest.c_str());
    g_autoptr(GError) copy_err = nullptr;
    if (!g_file_copy(src_file, dst_file, G_FILE_COPY_OVERWRITE, nullptr,
                     nullptr, nullptr, &copy_err)) {
      fl_method_call_respond_error(
          call, "stage_failed",
          copy_err ? copy_err->message : "无法读取原文件", nullptr, nullptr);
      return;
    }
    state->owned_temp_paths.insert(dest);
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(map, "name", fl_value_new_string(name.c_str()));
    fl_value_set_string_take(map, "path", fl_value_new_string(dest.c_str()));
    fl_method_call_respond_success(call, map, nullptr);
    return;
  }

  if (strcmp(method, "openLinkedDocument") == 0) {
    std::string path;
    int64_t size = 0, modified = 0;
    if (!ValidateExpectedFile(args, &path, &size, &modified, call)) return;
    g_autofree gchar* uuid = g_uuid_string_random();
    const std::string lease_id = uuid;
    state->leases[lease_id] = LinkedLease{path, size, modified};
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(map, "lease",
                             fl_value_new_string(lease_id.c_str()));
    fl_value_set_string_take(map, "path", fl_value_new_string(path.c_str()));
    fl_value_set_string_take(map, "size", fl_value_new_int(size));
    fl_value_set_string_take(map, "modified", fl_value_new_int(modified));
    if (LookupStringArg(args, "purpose") == "text-index") {
      fl_value_set_string_take(map, "offset", fl_value_new_int(0));
    }
    fl_method_call_respond_success(call, map, nullptr);
    return;
  }

  if (strcmp(method, "closeLinkedDocument") == 0) {
    state->leases.erase(LookupStringArg(args, "lease"));
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }

  if (strcmp(method, "inspectLinkedText") == 0) {
    std::string path;
    int64_t size = 0, modified = 0;
    if (!ValidateExpectedFile(args, &path, &size, &modified, call)) return;
    FILE* f = fopen(path.c_str(), "rb");
    if (!f) {
      fl_method_call_respond_error(call, "linked_missing", "无法打开原文件",
                                   nullptr, nullptr);
      return;
    }
    std::vector<uint8_t> buf(kLinkedChunkBytes);
    GChecksum* sum = g_checksum_new(G_CHECKSUM_SHA256);
    std::string encoding = LookupStringArg(args, "encoding");
    if (encoding.empty()) encoding = "auto";
    bool first = true;
    while (true) {
      const size_t n = fread(buf.data(), 1, buf.size(), f);
      if (n == 0) break;
      if (first) {
        encoding = ResolveTextEncoding(
            encoding, buf.data(), n, static_cast<int64_t>(n) == size);
        first = false;
      }
      g_checksum_update(sum, buf.data(), static_cast<gssize>(n));
    }
    fclose(f);
    const std::string digest = g_checksum_get_string(sum);
    g_checksum_free(sum);

    int64_t size_after = 0, mod_after = 0;
    if (!StatRegularFile(path, &size_after, &mod_after) ||
        size_after != size || mod_after != modified) {
      fl_method_call_respond_error(
          call, "linked_changed", "原文件已变化，请重新定位原文件", nullptr,
          nullptr);
      return;
    }
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(map, "reference",
                             fl_value_new_string(path.c_str()));
    fl_value_set_string_take(map, "encoding",
                             fl_value_new_string(encoding.c_str()));
    fl_value_set_string_take(map, "size", fl_value_new_int(size));
    fl_value_set_string_take(map, "modified", fl_value_new_int(modified));
    fl_value_set_string_take(map, "digest",
                             fl_value_new_string(digest.c_str()));
    fl_method_call_respond_success(call, map, nullptr);
    return;
  }

  if (strcmp(method, "readLinkedText") == 0 ||
      strcmp(method, "readLinkedBytes") == 0) {
    std::string path;
    int64_t size = 0, modified = 0;
    if (!ValidateExpectedFile(args, &path, &size, &modified, call)) return;
    FlValue* off_val = fl_value_lookup_string(args, "offset");
    if (!off_val || fl_value_get_type(off_val) != FL_VALUE_TYPE_INT) {
      fl_method_call_respond_error(call, "invalid_args", "缺少读取偏移量",
                                   nullptr, nullptr);
      return;
    }
    const int64_t offset = fl_value_get_int(off_val);
    if (offset < 0 || offset >= size) {
      fl_method_call_respond_error(call, "linked_changed", "原文件位置已变化",
                                   nullptr, nullptr);
      return;
    }
    FILE* f = fopen(path.c_str(), "rb");
    if (!f || fseeko(f, static_cast<off_t>(offset), SEEK_SET) != 0) {
      if (f) fclose(f);
      fl_method_call_respond_error(call, "read_failed", "无法读取原文件",
                                   nullptr, nullptr);
      return;
    }
    const size_t want = static_cast<size_t>(
        std::min<int64_t>(kLinkedChunkBytes, size - offset));
    std::vector<uint8_t> chunk(want);
    const size_t got = fread(chunk.data(), 1, want, f);
    fclose(f);
    if (got == 0) {
      fl_method_call_respond_error(call, "linked_changed", "原文件已变化",
                                   nullptr, nullptr);
      return;
    }
    if (strcmp(method, "readLinkedBytes") == 0) {
      g_autoptr(FlValue) bytes = fl_value_new_uint8_list(chunk.data(), got);
      fl_method_call_respond_success(call, bytes, nullptr);
      return;
    }
    const std::string enc = ResolveTextEncoding(
        LookupStringArg(args, "encoding"), chunk.data(), got,
        offset + static_cast<int64_t>(got) >= size);
    std::vector<uint8_t> utf8_out;
    size_t consumed = 0;
    if (!ConvertChunkToUtf8(
            enc, chunk.data(), got,
            offset + static_cast<int64_t>(got) >= size, &utf8_out,
            &consumed)) {
      fl_method_call_respond_error(
          call, "text_encoding",
          "原文件或文字编码已变化，请重新定位原文件或选择正确编码", nullptr,
          nullptr);
      return;
    }
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(
        map, "textBytes",
        fl_value_new_uint8_list(utf8_out.data(), utf8_out.size()));
    fl_value_set_string_take(
        map, "next", fl_value_new_int(offset + static_cast<int64_t>(consumed)));
    fl_method_call_respond_success(call, map, nullptr);
    return;
  }

  if (strcmp(method, "prepareBook") == 0 ||
      strcmp(method, "extractKindle") == 0 ||
      strcmp(method, "extractPdf") == 0) {
    fl_method_call_respond_error(
        call, "unsupported",
        "Linux 桌面端暂不支持直接导入该格式（建议先转为 EPUB 或 TXT）",
        nullptr, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(call, nullptr);
}

gboolean OnWindowButtonPress(GtkWidget* /*widget*/, GdkEventButton* event,
                             gpointer user_data) {
  auto* state = static_cast<DesktopChannelState*>(user_data);
  if (event) {
    state->last_button = static_cast<gint>(event->button);
    state->last_x_root = static_cast<gint>(event->x_root);
    state->last_y_root = static_cast<gint>(event->y_root);
    state->last_time = event->time;
  }
  return FALSE;
}

void HandleWindowControlsCall(FlMethodChannel* /*channel*/, FlMethodCall* call,
                              gpointer user_data) {
  auto* state = static_cast<DesktopChannelState*>(user_data);
  const gchar* method = fl_method_call_get_name(call);
  if (!state->parent_window) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (strcmp(method, "startDragging") == 0) {
    gtk_window_begin_move_drag(state->parent_window, state->last_button,
                               state->last_x_root, state->last_y_root,
                               state->last_time);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (strcmp(method, "minimize") == 0) {
    gtk_window_iconify(state->parent_window);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (strcmp(method, "toggleMaximize") == 0) {
    gboolean was_max = gtk_window_is_maximized(state->parent_window);
    if (was_max) {
      gtk_window_unmaximize(state->parent_window);
    } else {
      gtk_window_maximize(state->parent_window);
    }
    g_autoptr(FlValue) res = fl_value_new_bool(!was_max);
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }
  if (strcmp(method, "isMaximized") == 0) {
    g_autoptr(FlValue) res =
        fl_value_new_bool(gtk_window_is_maximized(state->parent_window));
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }
  if (strcmp(method, "close") == 0) {
    gtk_window_close(state->parent_window);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  fl_method_call_respond_not_implemented(call, nullptr);
}

void DestroyDesktopChannelState(gpointer data) {
  auto* state = static_cast<DesktopChannelState*>(data);
  for (const auto& path : state->owned_temp_paths) {
    g_unlink(path.c_str());
  }
  state->owned_temp_paths.clear();
  state->leases.clear();
  g_clear_object(&state->local_tools);
  g_clear_object(&state->book_documents);
  g_clear_object(&state->window_controls);
  delete state;
}

}  // namespace

void desktop_plugin_register(FlPluginRegistry* registry,
                             GtkWindow* parent_window,
                             GtkOverlay* root_overlay) {
  g_autoptr(FlPluginRegistrar) cse_registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry,
                                                  "LinovelibCsePlugin");
  linovelib_cse_linux_register(cse_registrar, parent_window, root_overlay);

  g_autoptr(FlPluginRegistrar) registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry, "DesktopPlugin");
  auto* state = new DesktopChannelState();
  state->parent_window = parent_window;

  if (root_overlay) {
    GtkWidget* view_widget = gtk_bin_get_child(GTK_BIN(root_overlay));
    if (view_widget) {
      g_signal_connect(view_widget, "button-press-event",
                       G_CALLBACK(OnWindowButtonPress), state);
    }
  }

  FlBinaryMessenger* messenger = fl_plugin_registrar_get_messenger(registrar);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  state->local_tools = fl_method_channel_new(messenger, kLocalToolsChannel,
                                             FL_METHOD_CODEC(codec));
  state->book_documents = fl_method_channel_new(
      messenger, kBookDocumentsChannel, FL_METHOD_CODEC(codec));
  state->window_controls = fl_method_channel_new(
      messenger, kWindowControlsChannel, FL_METHOD_CODEC(codec));

  fl_method_channel_set_method_call_handler(
      state->local_tools, HandleLocalToolsCall, state, nullptr);
  fl_method_channel_set_method_call_handler(
      state->book_documents, HandleBookDocumentsCall, state, nullptr);
  fl_method_channel_set_method_call_handler(
      state->window_controls, HandleWindowControlsCall, state,
      DestroyDesktopChannelState);
}
