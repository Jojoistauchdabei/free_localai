import 'package:flutter/material.dart';
import 'package:get/get.dart';

import 'chat_controller.dart';

class HomeController extends GetxController {
  final currentTab = 0.obs;

  /// Built the first time the Agent tab is opened, so unkernel does not
  /// boot with the rest of the app.
  final agentReady = false.obs;

  /// Built the first time the Apps tab is opened, so no WebView is created
  /// at startup.
  final appsReady = false.obs;

  /// Built the first time the Studio tab is opened, so the graphics card is
  /// not probed at startup.
  final studioReady = false.obs;

  // Tab order: Chat, Models, Server, Settings, Apps, Agent (Agent only where
  // the shell or the WebView exists), Studio (Linux x64, which has the shell).
  static const appsTab = 4;
  static const agentTab = 5;
  static const studioTab = 6;

  /// Root scaffold key — the chat sidebar hangs off the root so it slides
  /// over the bottom navigation bar instead of under it.
  final scaffoldKey = GlobalKey<ScaffoldState>();

  void changeTab(int index) {
    if (index != currentTab.value) {
      FocusManager.instance.primaryFocus?.unfocus();
      if (currentTab.value == 0 && Get.isRegistered<ChatController>()) {
        Get.find<ChatController>().cancelDictation();
      }
    }
    if (index == agentTab) agentReady.value = true;
    if (index == appsTab) appsReady.value = true;
    if (index == studioTab) studioReady.value = true;
    currentTab.value = index;
  }

  void openSidebar() => scaffoldKey.currentState?.openDrawer();

  void closeSidebar() => scaffoldKey.currentState?.closeDrawer();
}
