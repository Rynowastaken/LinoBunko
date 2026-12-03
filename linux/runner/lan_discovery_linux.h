#ifndef RUNNER_LAN_DISCOVERY_LINUX_H_
#define RUNNER_LAN_DISCOVERY_LINUX_H_

#include <flutter_linux/flutter_linux.h>

// Registers the org.mewx.wenku8/lan_discovery MethodChannel backed by Avahi.
void lan_discovery_linux_register(FlPluginRegistry* registry);

#endif  // RUNNER_LAN_DISCOVERY_LINUX_H_
