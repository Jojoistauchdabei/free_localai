import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:google_fonts/google_fonts.dart';
import '../controllers/home_controller.dart';
import '../widgets/chat_drawer.dart';
import 'agent_view.dart';
import 'apps_view.dart';
import 'chat_view.dart';
import 'model_view.dart';
import 'server_view.dart';
import 'settings_view.dart';
import 'studio_view.dart';
import '../core/haptics.dart';
import '../core/ui.dart';
import '../services/agent_webview_service.dart';
import '../services/comfy/comfy_studio_service.dart';
import '../services/unkernel_shell.dart';

class HomeView extends GetView<HomeController> {
  const HomeView({super.key});

  /// The Agent tab needs the shell (desktop) or the WebView (Android/iPad/
  /// macOS); on the web there is neither.
  bool get _agentAvailable =>
      UnkernelShell.isSupported ||
      AgentWebviewService.isSupportedOnThisPlatform;

  /// The tab bar.
  List<_NavItem> get _tabs => [
        const _NavItem(
            icon: Icons.chat_bubble_outline_rounded,
            activeIcon: Icons.chat_bubble_rounded,
            label: 'Chat'),
        const _NavItem(
            icon: Icons.layers_outlined,
            activeIcon: Icons.layers_rounded,
            label: 'Models'),
        const _NavItem(
            icon: Icons.lan_outlined,
            activeIcon: Icons.lan_rounded,
            label: 'Server'),
        const _NavItem(
            icon: Icons.settings_outlined,
            activeIcon: Icons.settings,
            label: 'Settings'),
        const _NavItem(
            icon: Icons.widgets_outlined,
            activeIcon: Icons.widgets_rounded,
            label: 'Apps'),
        if (_agentAvailable)
          const _NavItem(
              icon: Icons.smart_toy_outlined,
              activeIcon: Icons.smart_toy_rounded,
              label: 'Agent'),
        if (ComfyStudioService.isSupported)
          const _NavItem(
              icon: Icons.brush_outlined,
              activeIcon: Icons.brush_rounded,
              label: 'Studio'),
      ];

  bool get _isWide {
    // Force bottom navbar for all layouts per user request
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return _TabShortcuts(
      count: _tabs.length,
      onTab: controller.changeTab,
      child: Obx(() => Scaffold(
          key: controller.scaffoldKey,
          backgroundColor: isDark ? Colors.black : Colors.white,
          drawer: const ChatDrawer(),
          drawerScrimColor: Colors.black.withValues(alpha: isDark ? 0.6 : 0.32),
          // Edge-swipe only where the sidebar makes sense.
          drawerEnableOpenDragGesture: controller.currentTab.value == 0,
          drawerEdgeDragWidth: 28,
          body: Obx(() {
            final content = IndexedStack(
              index: controller.currentTab.value,
              children: [
                const ChatView(),
                const ModelView(),
                const ServerView(),
                const SettingsView(),
                controller.appsReady.value
                    ? const AppsView()
                    : const SizedBox.shrink(),
                if (_agentAvailable)
                  controller.agentReady.value
                      ? const AgentView()
                      : const SizedBox.shrink(),
                if (ComfyStudioService.isSupported)
                  controller.studioReady.value
                      ? const StudioView()
                      : const SizedBox.shrink(),
              ],
            );
            if (_isWide) {
              return Row(children: [
                _buildSidebar(context, isDark),
                VerticalDivider(
                    width: 0.5,
                    thickness: 0.5,
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.08)
                        : Colors.black.withValues(alpha: 0.08)),
                Expanded(child: content),
              ]);
            }
            return content;
          }),
          bottomNavigationBar:
              _isWide ? null : _buildBottomNav(context, isDark),
        )),
    );
  }

  Widget _buildBottomNav(BuildContext context, bool isDark) {
    final accent = isDark ? const Color(0xFF0A84FF) : const Color(0xFF007AFF);
    final muted = isDark ? const Color(0xFFA1A1A6) : const Color(0xFF65656B);
    final current = controller.currentTab.value;
    return Container(
      decoration: BoxDecoration(
        color: isDark ? Colors.black : Colors.white,
        border: Border(
            top: BorderSide(
          color: isDark
              ? Colors.white.withValues(alpha: 0.08)
              : Colors.black.withValues(alpha: 0.08),
          width: 0.5,
        )),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 60,
          // On wide windows the tabs stay together in the middle.
          child: CentredWidth(
            max: _tabs.length * 96,
            child: Row(children: [
              for (var i = 0; i < _tabs.length; i++)
                Expanded(
                  child: Semantics(
                    selected: current == i,
                    button: true,
                    excludeSemantics: true,
                    label: _tabs[i].label,
                    onTap: () => controller.changeTab(i),
                    child: PlainTap(
                      onTap: () {
                        if (current != i) Haptics.selectionClick();
                        controller.changeTab(i);
                      },
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          AnimatedContainer(
                            duration: const Duration(milliseconds: 160),
                            width: 46,
                            height: 30,
                            decoration: BoxDecoration(
                              color: current == i
                                  ? accent.withValues(alpha: 0.13)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(15),
                            ),
                            child: AnimatedSwitcher(
                              duration: const Duration(milliseconds: 160),
                              child: Icon(
                                current == i
                                    ? _tabs[i].activeIcon
                                    : _tabs[i].icon,
                                key: ValueKey(current == i),
                                size: 23,
                                color: current == i ? accent : muted,
                              ),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Flexible(
                              child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(_tabs[i].label,
                                      maxLines: 1,
                                      style: GoogleFonts.inter(
                                          fontSize: 10.5,
                                          letterSpacing: 0.1,
                                          fontWeight: current == i
                                              ? FontWeight.w600
                                              : FontWeight.w500,
                                          color:
                                              current == i ? accent : muted)))),
                        ],
                      ),
                    ),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _buildSidebar(BuildContext context, bool isDark) {
    final accent = isDark ? const Color(0xFF0A84FF) : const Color(0xFF007AFF);
    final muted = Theme.of(context).hintColor;

    return Container(
      width: 76,
      color: isDark ? Colors.black : Colors.white,
      child: Column(children: [
        // const SizedBox(height: 20),
        // Image.asset(
        //   'assets/icons/appicon.png',
        //   width: 40,
        //   height: 40,
        // ),
        // const SizedBox(height: 20),
        Expanded(child: Obx(() {
          final current = controller.currentTab.value;
          return ListView.builder(
            itemCount: _tabs.length,
            itemBuilder: (_, i) {
              final tab = _tabs[i];
              final sel = current == i;
              return Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                child: Material(
                  color:
                      sel ? accent.withValues(alpha: 0.12) : Colors.transparent,
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => controller.changeTab(i),
                    child: SizedBox(
                      height: 52,
                      child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(sel ? tab.activeIcon : tab.icon,
                                color: sel ? accent : muted, size: 20),
                            const SizedBox(height: 3),
                            Text(tab.label,
                                style: GoogleFonts.inter(
                                    fontSize: 10,
                                    fontWeight:
                                        sel ? FontWeight.w600 : FontWeight.w400,
                                    color: sel ? accent : muted)),
                          ]),
                    ),
                  ),
                ),
              );
            },
          );
        })),
        const SizedBox(height: 16),
      ]),
    );
  }
}

/// Ctrl+1 to Ctrl+9 (Cmd on a Mac) open the tabs, whatever has the focus.
class _TabShortcuts extends StatefulWidget {
  final int count;
  final ValueChanged<int> onTab;
  final Widget child;
  const _TabShortcuts(
      {required this.count, required this.onTab, required this.child});

  @override
  State<_TabShortcuts> createState() => _TabShortcutsState();
}

class _TabShortcutsState extends State<_TabShortcuts> {
  static final _digits = [
    LogicalKeyboardKey.digit1,
    LogicalKeyboardKey.digit2,
    LogicalKeyboardKey.digit3,
    LogicalKeyboardKey.digit4,
    LogicalKeyboardKey.digit5,
    LogicalKeyboardKey.digit6,
    LogicalKeyboardKey.digit7,
    LogicalKeyboardKey.digit8,
    LogicalKeyboardKey.digit9,
  ];

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final keys = HardwareKeyboard.instance;
    if (!(keys.isControlPressed || keys.isMetaPressed) ||
        keys.isAltPressed ||
        keys.isShiftPressed) {
      return false;
    }
    final index = _digits.indexOf(event.logicalKey);
    if (index < 0 || index >= widget.count) return false;
    // Not behind an open sheet or dialog.
    if (ModalRoute.isCurrentOf(context) == false) return false;
    widget.onTab(index);
    return true;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _NavItem {
  final IconData icon;
  final IconData activeIcon;
  final String label;
  const _NavItem(
      {required this.icon, required this.activeIcon, required this.label});
}
