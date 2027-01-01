import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:privatelm/controllers/apps_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/ui.dart';
import 'package:privatelm/models/agent_mesh_host.dart';
import 'package:privatelm/models/agent_session.dart';
import 'package:privatelm/models/cluster_task.dart';
import 'package:privatelm/models/workspace.dart';
import 'package:privatelm/services/agent_mesh_service.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/apps_service.dart';
import 'package:privatelm/services/cluster_service.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/mesh/mesh_logic.dart';
import 'package:privatelm/services/mesh_service.dart';
import 'package:privatelm/services/resources/lock_store.dart';
import 'package:privatelm/services/workspace_service.dart';
import 'package:privatelm/views/cluster_view.dart';
import 'package:privatelm/views/log_view.dart';
import 'package:privatelm/views/resources_view.dart';
import 'package:privatelm/views/settings_view.dart';
import 'package:privatelm/views/workspace_view.dart';

/// Any local font stands in for Inter: only the sizes matter here.
Future<void> _loadFonts() async {
  final flutter = Platform.environment['FLUTTER_ROOT'];
  final file = File('$flutter/bin/cache/artifacts/material_fonts/'
      'Roboto-Regular.ttf');
  if (flutter == null || !file.existsSync()) return;
  final bytes = ByteData.sublistView(file.readAsBytesSync());
  for (final weight in ['regular', '500', '600', '700']) {
    await (FontLoader('Inter_$weight')..addFont(Future.value(bytes))).load();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    GoogleFonts.config.allowRuntimeFetching = false;
    await _loadFonts();
  });
  tearDown(Get.reset);

  void size(WidgetTester tester, double width, double height) {
    tester.view.physicalSize = Size(width, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Widget app(Widget home, {double scale = 1}) => GetMaterialApp(
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!),
        home: home,
      );

  Future<void> hideToasts(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  }

  testWidgets('Save app writes to the app that is open in the editor',
      (tester) async {
    await tester.pumpWidget(app(const Scaffold()));
    final service = _Apps();
    Get.put<AppsService>(service);
    final apps = Get.put(AppsController());
    await service.save('A', 'one');
    await apps.loadDraft(apps.current!);
    apps.editorController.text = 'edited';
    expect(apps.draftEdited, isTrue);
    expect(apps.draftOutdated, isFalse);

    // The agent saves another app, which is now the newest one.
    await service.save('B', 'two');
    expect(apps.current!.name, 'A');
    await apps.renameCurrent('C');
    expect(apps.editorController.text, 'edited');
    await apps.saveDraft();
    expect(service.files, {'C': 'edited', 'B': 'two'});
    expect(apps.draftEdited, isFalse);
    expect(apps.draftOutdated, isFalse);

    // The agent changes the open app: the user is asked before replacing it.
    await service.save('C', 'three');
    expect(apps.draftOutdated, isTrue);
    await tester.pump();
    await hideToasts(tester);
  });

  group('workspace editor', () {
    late WorkspaceService service;
    setUp(() {
      Get.put<HiveService>(_Hive());
      service = Get.put(WorkspaceService());
    });

    Future<Workspace> open(WidgetTester tester, {bool isNew = false}) async {
      await tester.pumpWidget(app(const Text('home')));
      final ws = await service.create();
      unawaited(Get.to(
          () => WorkspaceEditorView(workspaceId: ws.id, isNew: isNew)));
      await tester.pumpAndSettle();
      return ws;
    }

    testWidgets('Done closes the page while a toast is open', (tester) async {
      await open(tester);
      showToast('Files added', '1 file');
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('Done'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(WorkspaceEditorView), findsNothing);
      await hideToasts(tester);
    });

    testWidgets('the back button keeps the edits', (tester) async {
      final ws = await open(tester);
      await tester.enterText(find.byType(TextField).first, 'My project');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(service.byId(ws.id)!.name, 'My project');
    });

    testWidgets('a new workspace left empty is removed', (tester) async {
      await open(tester, isNew: true);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(service.workspaces, isEmpty);
    });
  });

  testWidgets('log details stay with their entry', (tester) async {
    final logs = Get.put(AppLogService());
    logs.info('first', details: 'details-first');
    await tester.pumpWidget(app(const LogView()));
    await tester.tap(find.text('Show details'));
    await tester.pumpAndSettle();
    logs.info('second', details: 'details-second');
    await tester.pumpAndSettle();
    expect(find.text('details-first'), findsOneWidget);
    expect(find.text('details-second'), findsNothing);
  });

  testWidgets('resources show this device while a peer is silent',
      (tester) async {
    final mesh = _Mesh();
    Get.put<MeshClusterService>(mesh);
    Get.put<ClusterService>(_Cluster());
    size(tester, 360, 740);
    await tester.runAsync(() async {
      await tester.pumpWidget(app(const ResourcesView()));
      for (var i = 0; i < 100 && mesh.asked == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    });
    await tester.pump();
    expect(mesh.asked, 2, reason: 'peers are asked in parallel');
    expect(find.text('Total (1 device)'), findsOneWidget);
    mesh.answer.complete(null);
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.textContaining('No answer from phone, tablet'), findsOneWidget);
  });

  for (final (width, height, scale) in [
    (360.0, 740.0, 1.0),
    (360.0, 740.0, 2.0),
    (1280.0, 800.0, 1.0),
    (1920.0, 1080.0, 1.0),
  ]) {
    testWidgets('hosted model name is readable at $width px x$scale',
        (tester) async {
      size(tester, width, height);
      await tester.pumpWidget(app(
          Scaffold(
              body: ListView(children: [
            AppGroup(children: [
              HostedModelRow(
                model: const MeshHostedModel(
                    nodeId: 'n',
                    nodeName: 'Pixel',
                    modelName: 'lfm2.5-1.2b-instruct-q4_k_m.gguf'),
                onJoin: () {},
                onManage: () {},
              ),
            ]),
          ])),
          scale: scale));
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.textContaining('lfm2.5')).width,
          greaterThan(200));
      expect(find.text('Join pool'), findsOneWidget);
    });
  }

  group('Agent Mesh sheet', () {
    late _AgentMesh mesh;
    late _Settings settings;
    setUp(() {
      mesh = _AgentMesh();
      Get.put<AgentMeshService>(mesh);
      settings = _Settings(mesh);
      Get.put<SettingsController>(settings);
    });

    Future<void> show(WidgetTester tester) => tester.pumpWidget(app(
        const Scaffold(body: SingleChildScrollView(child: AgentMeshSheet())),
        scale: 1.4));

    testWidgets('selects an agent for the chat', (tester) async {
      size(tester, 360, 740);
      await show(tester);
      await tester.tap(find.text('box.lan'));
      await tester.pumpAndSettle();
      expect(settings.inferenceMode.value, 'local');
      await tester.tap(find.text('coder'));
      await tester.pump();
      expect(settings.inferenceMode.value, 'agentmesh');
      expect(mesh.activeAgentName.value, 'coder');
      expect(tester.takeException(), isNull);
      await hideToasts(tester);
    });

    testWidgets('shows why connecting failed', (tester) async {
      mesh.failure = StateError('host is down');
      await show(tester);
      await tester.tap(find.text('box.lan'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Could not connect'), findsOneWidget);
      expect(find.text('No host connected'), findsOneWidget);
      await hideToasts(tester);
    });
  });
}

class _Apps extends AppsService {
  final files = <String, String>{};
  int _time = 0;

  @override
  Future<void> load() async {}
  @override
  Future<String?> read(String name) async => files[name];
  @override
  Future<String?> save(String name, String html,
      {bool overwrite = true,
      bool Function()? isCancelled,
      void Function()? onSaved}) async {
    files[name] = html;
    apps.removeWhere((a) => a.name == name);
    apps.insert(0, _entry(name, DateTime(2026).add(Duration(days: ++_time))));
    return null;
  }

  @override
  Future<String?> rename(AppEntry app, String newName) async {
    files[newName] = files.remove(app.name)!;
    apps.removeWhere((a) => a.name == app.name);
    apps.add(_entry(newName, app.updatedAt));
    return null;
  }

  AppEntry _entry(String name, DateTime time) =>
      AppEntry(name: name, directoryPath: '/$name', updatedAt: time);
}

class _Hive extends HiveService {
  @override
  List<Map<dynamic, dynamic>> getAllWorkspaces() => [];
  @override
  Future<void> saveWorkspace(String id, Map<String, dynamic> data) async {}
  @override
  Future<void> deleteWorkspace(String id) async {}
}

class _Node implements MeshNodeInfo {
  _Node(this.id, this.name);
  @override
  final String id;
  @override
  final String name;
  @override
  String get controlEndpoint => 'peer:1';
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Mesh extends GetxService implements MeshClusterService {
  final answer = Completer<Map<String, dynamic>?>();
  int asked = 0;
  @override
  final nodes = <MeshNodeInfo>[_Node('1', 'phone'), _Node('2', 'tablet')].obs;
  @override
  String get nodeId => 'me';
  @override
  String get nodeName => 'me';
  @override
  bool get selfIsMaster => true;
  @override
  final lockStore = LockStore();
  @override
  List<ClusterTask> tasksLocal() => [];
  @override
  Future<Map<String, dynamic>?> fetchPeerMetrics(String endpoint) {
    asked++;
    return answer.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

class _Cluster extends GetxService implements ClusterService {
  @override
  void refreshLocalCpuDevice() {}
  @override
  Future<void> refreshLocalMetrics() async {}
  @override
  Future<void> refreshLocalGpuDevices() async {}
  @override
  final localCpuDevice = Rxn<LocalCpuDevice>();
  @override
  final localGpuDevices = <LocalGpuDevice>[].obs;
  @override
  String? get splitSummary => null;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

class _AgentMesh extends GetxService implements AgentMeshService {
  Object? failure;
  @override
  final hosts = [
    AgentMeshHost(id: 'h', host: 'box.lan', port: 22, user: 'root')
  ];
  @override
  final isConnected = false.obs;
  @override
  final currentHostId = Rxn<String>();
  @override
  final activeAgentName = Rxn<String>();
  @override
  AgentMeshHost? get currentHost => hosts.first;
  @override
  Future<void> connect(String hostId) async {
    if (failure case final error?) throw error;
    currentHostId.value = hostId;
    isConnected.value = true;
  }

  @override
  Future<List<AgentSession>> list() async => const [
        AgentSession(id: '1', name: 'coder', host: 'box.lan', status: 'idle'),
      ];
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}

class _Settings extends GetxController implements SettingsController {
  _Settings(this.mesh);
  final _AgentMesh mesh;
  @override
  final inferenceMode = 'local'.obs;
  @override
  late final agentMeshHosts = mesh.hosts.obs;
  @override
  Future<void> connectAgentMeshHost(String id) => mesh.connect(id);
  @override
  Future<void> setActiveAgentMesh(String? name) async =>
      mesh.activeAgentName.value = name;
  @override
  Future<void> setInferenceMode(String mode) async =>
      inferenceMode.value = mode;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}
