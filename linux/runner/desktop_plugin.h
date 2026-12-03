#ifndef RUNNER_DESKTOP_PLUGIN_H_
#define RUNNER_DESKTOP_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Registers Linux desktop local_tools and book_documents channels.
void desktop_plugin_register(FlPluginRegistry* registry,
                             GtkWindow* parent_window,
                             GtkOverlay* root_overlay);

#endif  // RUNNER_DESKTOP_PLUGIN_H_
