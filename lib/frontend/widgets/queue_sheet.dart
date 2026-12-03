import 'package:flutter/material.dart';

import '../../backend/controllers/playback_controller.dart';
import '../../backend/controllers/controller_state.dart';
import 'application_binding.dart';
import 'design_widgets.dart';

class LiveQueueSheet extends StatelessWidget {
  const LiveQueueSheet({super.key, required this.actions});
  final FrontendActions actions;
  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([
      actions.dependencies.playback,
      actions.dependencies.library,
    ]),
    builder: (context, _) {
      final controller = actions.dependencies.playback;
      final state = controller.state;
      final data = state.data;
      final firstUpcoming = (data.queueIndex ?? -1) + 1;
      final canEdit =
          !data.queueReadOnly && state.status != ControllerStatus.loading;
      final latest = {
        for (final song in actions.dependencies.library.state.data.songs)
          song.songId: song,
      };
      Future<void> act(Future<void> Function() operation) async {
        try {
          await operation();
        } catch (error) {
          if (context.mounted) {
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text(actionError(error))));
          }
        }
      }

      void move(QueueOccurrence occurrence, int index) => act(
        () => controller.reorderUpcoming(
          occurrence.id,
          index,
          revision: data.revision,
        ),
      );
      return SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * .85,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('Queue', style: headingStyle),
                if (data.queueReadOnly)
                  const Text(
                    'BLE shows the current track. Connect over Wi-Fi to view and edit the full queue.',
                    style: mutedStyle,
                  ),
                const Text('Now Playing', style: titleStyle),
                if (data.selectedSong != null)
                  SongRow(
                    key: const ValueKey('queue-now-playing'),
                    song:
                        latest[data.selectedSong!.songId] ?? data.selectedSong!,
                    trailing: const Icon(Icons.radio_button_checked),
                  )
                else
                  const Text('No song playing', style: mutedStyle),
                const SizedBox(height: 16),
                const Text('Up Next', style: titleStyle),
                if (firstUpcoming >= data.queue.length)
                  const Text('No upcoming songs', style: mutedStyle),
                ReorderableListView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  buildDefaultDragHandles: false,
                  itemCount: data.queue.length - firstUpcoming,
                  onReorderItem: (oldIndex, newIndex) {
                    if (canEdit) {
                      move(
                        data.occurrences[firstUpcoming + oldIndex],
                        firstUpcoming + newIndex,
                      );
                    }
                  },
                  itemBuilder: (_, visibleIndex) {
                    final index = firstUpcoming + visibleIndex;
                    final occurrence = data.occurrences[index];
                    final song =
                        latest[data.queue[index].songId] ?? data.queue[index];
                    Future<void> select() => act(
                      () => controller.selectOccurrence(
                        occurrence.id,
                        revision: data.revision,
                      ),
                    );
                    return Column(
                      key: ValueKey(occurrence.id),
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SongRow(
                          key: ValueKey('queue-occurrence-$index'),
                          song: song,
                          onTap: canEdit ? select : null,
                          trailing: IconButton(
                            tooltip: 'Select queue occurrence ${index + 1}',
                            icon: const Icon(Icons.play_arrow),
                            onPressed: canEdit ? select : null,
                          ),
                        ),
                        Wrap(
                          spacing: 4,
                          runSpacing: 4,
                          children: [
                            ReorderableDragStartListener(
                              index: visibleIndex,
                              enabled: canEdit,
                              child: const Padding(
                                padding: EdgeInsets.all(12),
                                child: Icon(
                                  Icons.drag_handle,
                                  semanticLabel: 'Drag upcoming occurrence',
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Move queue occurrence ${index + 1} up',
                              onPressed: !canEdit || index == firstUpcoming
                                  ? null
                                  : () => move(occurrence, index - 1),
                              icon: const Icon(Icons.arrow_upward),
                            ),
                            IconButton(
                              tooltip:
                                  'Move queue occurrence ${index + 1} down',
                              onPressed:
                                  !canEdit || index == data.queue.length - 1
                                  ? null
                                  : () => move(occurrence, index + 1),
                              icon: const Icon(Icons.arrow_downward),
                            ),
                            IconButton(
                              tooltip: 'Remove queue occurrence ${index + 1}',
                              onPressed: !canEdit
                                  ? null
                                  : () => act(
                                      () => controller.removeUpcoming(
                                        occurrence.id,
                                      ),
                                    ),
                              icon: const Icon(Icons.remove_circle_outline),
                            ),
                          ],
                        ),
                      ],
                    );
                  },
                ),
                if (state.error != null) Text(actionError(state.error!)),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Close'),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
