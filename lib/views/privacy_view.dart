import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../services/cloud_service.dart';
import 'store_page.dart';

Future<bool> confirmCloudSharing(String destination) async {
  final context = Get.overlayContext;
  if (context == null) return false;
  return await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: const Text('Allow cloud processing?'),
          content: Text('PrivateLM will send requests to $destination. '
              'These may include chat history, attachments, workspace content, '
              'agent instructions and task results. The provider may retain '
              'this data under its own policy.\n\n'
              'This applies to chats, agents and tasks until you restart '
              'PrivateLM or revoke access in Settings → Privacy.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Allow for this session'),
            ),
          ],
        ),
      ) ??
      false;
}

class PrivacyView extends StatelessWidget {
  const PrivacyView({super.key});

  @override
  Widget build(BuildContext context) {
    final cloud = Get.find<CloudService>();
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Privacy')),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                for (final (icon, title, body) in const [
                  (
                    Icons.phone_android,
                    'On this device',
                    'Local models run on your device. PrivateLM stores chats, files, settings and API keys locally. Delete conversations in Chats and remove downloaded models in My models. Copies you export remain outside the app.'
                  ),
                  (
                    Icons.cloud_outlined,
                    'Cloud and connected servers',
                    'Cloud requests can include previous messages, images, document text and workspace instructions. Connected servers, agents and mesh devices can process data you send to them. Only connect to services you trust. Deleting a chat does not delete copies held by a provider.'
                  ),
                  (
                    Icons.tune,
                    'Device permissions',
                    'Camera and photos let you attach or save images. Dictation uses your system speech service, which may process audio online. Local network access connects nearby devices. Manage permissions in your device settings.'
                  ),
                  (
                    Icons.download_outlined,
                    'Network requests',
                    'Downloads, model lists and fonts can contact external hosts, which receive your network address. Local generation does not require a cloud API key.'
                  ),
                ]) ...[
                  Row(children: [
                    Icon(icon, color: theme.colorScheme.primary),
                    const SizedBox(width: 12),
                    Expanded(
                        child: Text(title, style: theme.textTheme.titleMedium)),
                  ]),
                  const SizedBox(height: 8),
                  Text(body,
                      style: theme.textTheme.bodyMedium?.copyWith(height: 1.5)),
                  const SizedBox(height: 24),
                ],
                if (privacyUrl != null)
                  ListTile(
                    leading: const Icon(Icons.policy_outlined),
                    title: const Text('Privacy policy'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => StorePage(
                              title: 'Privacy policy', url: privacyUrl!),
                        )),
                  ),
                Obx(() {
                  final destination = cloud.allowedDestination.value;
                  if (destination == null) return const SizedBox.shrink();
                  return OutlinedButton.icon(
                    onPressed: cloud.revokeAccess,
                    icon: const Icon(Icons.cloud_off_outlined),
                    label: Text('Revoke access for $destination'),
                  );
                }),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
