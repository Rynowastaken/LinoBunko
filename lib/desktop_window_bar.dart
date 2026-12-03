import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'local_platform.dart';

/// Transparent desktop window titlebar overlay wrapping the Navigator subtree.
/// Content and reader paper paint edge-to-edge underneath while AppWindowInsets
/// reserves top clearance for the drag strip and window caption buttons.
class DesktopWindowFrame extends StatefulWidget {
  const DesktopWindowFrame({super.key, required this.child});

  final Widget child;

  @override
  State<DesktopWindowFrame> createState() => _DesktopWindowFrameState();
}

class _DesktopWindowFrameState extends State<DesktopWindowFrame> {
  final _probeKey = GlobalKey();
  final _iconBrightness = ValueNotifier<Brightness?>(null);

  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addPersistentFrameCallback(_syncStatusBrightness);
  }

  void _syncStatusBrightness(Duration _) {
    if (!mounted) return;
    final render = _probeKey.currentContext?.findRenderObject();
    if (render is! _RenderOverlayStyleProbe) return;
    final next = render.readStatusIconBrightness();
    if (next == _iconBrightness.value) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final latest = render.attached ? render.readStatusIconBrightness() : null;
      if (latest != _iconBrightness.value) {
        _iconBrightness.value = latest;
      }
    });
  }

  @override
  void dispose() {
    _iconBrightness.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!LocalPlatform.desktop) return widget.child;
    return Stack(
      fit: StackFit.expand,
      children: [
        _OverlayStyleProbe(
          key: _probeKey,
          child: widget.child,
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: DesktopWindowBar.height,
          child: ValueListenableBuilder<Brightness?>(
            valueListenable: _iconBrightness,
            builder: (context, brightness, _) =>
                DesktopWindowBar(statusIconBrightness: brightness),
          ),
        ),
      ],
    );
  }
}

class _OverlayStyleProbe extends SingleChildRenderObjectWidget {
  const _OverlayStyleProbe({super.key, required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderOverlayStyleProbe();
}

class _RenderOverlayStyleProbe extends RenderProxyBox {
  @override
  bool get isRepaintBoundary => true;

  Brightness? readStatusIconBrightness() {
    final sample = hasSize
        ? Offset(
            (size.width - 64.0).clamp(12.0, double.infinity),
            DesktopWindowBar.height * 0.5,
          )
        : const Offset(12, 12);
    return layer
        ?.find<SystemUiOverlayStyle>(sample)
        ?.statusBarIconBrightness;
  }
}

class DesktopWindowBar extends StatefulWidget {
  const DesktopWindowBar({super.key, this.statusIconBrightness});

  final Brightness? statusIconBrightness;
  static const channel = MethodChannel('org.mewx.wenku8/window_controls');
  static const double height = 32;

  @override
  State<DesktopWindowBar> createState() => _DesktopWindowBarState();
}

class _DesktopWindowBarState extends State<DesktopWindowBar> {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    unawaited(_syncMaximized());
  }

  Future<void> _syncMaximized() async {
    try {
      final value = await DesktopWindowBar.channel.invokeMethod<bool>(
        'isMaximized',
      );
      if (mounted && value != null && value != _maximized) {
        setState(() => _maximized = value);
      }
    } on MissingPluginException {
      // Hosts without window controls fall back cleanly.
    }
  }

  Future<void> _invoke(String method) async {
    try {
      await DesktopWindowBar.channel.invokeMethod<void>(method);
    } on MissingPluginException {
      // Ignore on unsupported runners.
    }
  }

  Future<void> _toggleMaximize() async {
    try {
      final next = await DesktopWindowBar.channel.invokeMethod<bool>(
        'toggleMaximize',
      );
      if (mounted && next != null) {
        setState(() => _maximized = next);
      }
    } on MissingPluginException {
      // Ignore on unsupported runners.
    }
  }

  @override
  Widget build(BuildContext context) {
    final appDark = Theme.of(context).brightness == Brightness.dark;
    // AnnotatedRegion sets statusBarIconBrightness to light on dark surfaces
    // and dark on light surfaces (including cream/white reader paper).
    final onDarkSurface = switch (widget.statusIconBrightness) {
      Brightness.light => true,
      Brightness.dark => false,
      null => appDark,
    };
    final foreground = onDarkSurface
        ? const Color(0xFFEBEAE6)
        : const Color(0xFF1C1B19);

    return SizedBox(
      height: DesktopWindowBar.height,
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onPanStart: (_) => unawaited(_invoke('startDragging')),
              onDoubleTap: () => unawaited(_toggleMaximize()),
              child: const SizedBox.expand(),
            ),
          ),
          _WindowCaptionButton(
            tooltip: '最小化',
            icon: CupertinoIcons.minus,
            foreground: foreground,
            onDarkSurface: onDarkSurface,
            onPressed: () => unawaited(_invoke('minimize')),
          ),
          _WindowCaptionButton(
            tooltip: _maximized ? '还原' : '最大化',
            icon: _maximized
                ? CupertinoIcons.square_on_square
                : CupertinoIcons.square,
            iconSize: 13,
            foreground: foreground,
            onDarkSurface: onDarkSurface,
            onPressed: () => unawaited(_toggleMaximize()),
          ),
          _WindowCaptionButton(
            tooltip: '关闭',
            icon: CupertinoIcons.xmark,
            foreground: foreground,
            onDarkSurface: onDarkSurface,
            danger: true,
            onPressed: () => unawaited(_invoke('close')),
          ),
          const SizedBox(width: 6),
        ],
      ),
    );
  }
}

class _WindowCaptionButton extends StatefulWidget {
  const _WindowCaptionButton({
    required this.tooltip,
    required this.icon,
    required this.foreground,
    required this.onDarkSurface,
    required this.onPressed,
    this.iconSize = 14,
    this.danger = false,
  });

  final String tooltip;
  final IconData icon;
  final Color foreground;
  final bool onDarkSurface;
  final VoidCallback onPressed;
  final double iconSize;
  final bool danger;

  @override
  State<_WindowCaptionButton> createState() => _WindowCaptionButtonState();
}

class _WindowCaptionButtonState extends State<_WindowCaptionButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final hoverTint = widget.danger
        ? const Color(0xFFE5484D).withValues(alpha: _pressed ? .30 : .18)
        : widget.foreground.withValues(
            alpha: _pressed
                ? (widget.onDarkSurface ? .14 : .12)
                : (widget.onDarkSurface ? .08 : .06),
          );
    final iconColor = widget.danger && _hovered
        ? (widget.onDarkSurface
              ? const Color(0xFFFF8A8E)
              : const Color(0xFFC62828))
        : widget.foreground.withValues(alpha: _hovered ? .95 : .72);

    return Semantics(
      button: true,
      label: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: widget.onPressed,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOutCubic,
            width: 34,
            height: 26,
            margin: const EdgeInsets.symmetric(horizontal: 1),
            decoration: BoxDecoration(
              color: _hovered || _pressed ? hoverTint : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              widget.icon,
              size: widget.iconSize,
              color: iconColor,
            ),
          ),
        ),
      ),
    );
  }
}
