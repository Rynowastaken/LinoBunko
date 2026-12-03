#ifndef RUNNER_LINOVELIB_CSE_LINUX_H_
#define RUNNER_LINOVELIB_CSE_LINUX_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Registers the org.mewx.wenku8/linovelib_cse method channel backed by WebKitGTK.
void linovelib_cse_linux_register(FlPluginRegistrar* registrar,
                                  GtkWindow* parent_window,
                                  GtkOverlay* root_overlay);

#endif  // RUNNER_LINOVELIB_CSE_LINUX_H_
