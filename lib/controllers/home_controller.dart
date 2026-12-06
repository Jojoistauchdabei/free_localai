import 'package:flutter/material.dart';
import 'package:get/get.dart';

class HomeController extends GetxController {
  final currentTab = 0.obs;

  /// Built the first time the Agent tab is opened, so unkernel does not
  /// boot with the rest of the app.
  final agentReady = false.obs;

  static const agentTab = 4;

  /// Root scaffold key — the chat sidebar hangs off the root so it slides
  /// over the bottom navigation bar instead of under it.
  final scaffoldKey = GlobalKey<ScaffoldState>();

  void changeTab(int index) {
    if (index == agentTab) agentReady.value = true;
    currentTab.value = index;
  }

  void openSidebar() => scaffoldKey.currentState?.openDrawer();

  void closeSidebar() => scaffoldKey.currentState?.closeDrawer();
}
