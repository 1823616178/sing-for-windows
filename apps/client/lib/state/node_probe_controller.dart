import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/client_models.dart';
import 'client_controller.dart';

// Keep results when switching pages or closing the drawer, but invalidate the
// entire run when the kernel session or its running profile changes.
typedef _ProbeScope = (String, String, int);

_ProbeScope? _scope(AppSnapshot snap) {
  final profile = snap.activeProfile;
  final sid = snap.sessionId;
  if (sid == null ||
      profile == null ||
      snap.phase != ConnectionPhase.connected ||
      !snap.controlApiHealthy) {
    return null;
  }
  return (sid, profile.id, profile.revision);
}

final nodeProbeProvider =
    StateNotifierProvider<NodeProbeController, NodeProbeState>((ref) {
      ref.watch(clientControllerProvider.select((ui) => _scope(ui.snapshot)));
      return NodeProbeController(ref.watch(clientControllerProvider.notifier));
    });

class NodeProbeState {
  const NodeProbeState({
    this.delays = const {},
    this.testing = false,
    this.probingTag,
    this.result,
  });

  final Map<String, int?> delays;
  final bool testing;
  final String? probingTag;
  final String? result;
  bool get busy => testing || probingTag != null;
}

class NodeProbeController extends StateNotifier<NodeProbeState> {
  NodeProbeController(this._client)
    : _session = _scope(_client.currentSnapshot),
      tags = {
        for (final node
            in _client.currentSnapshot.activeProfile?.nodes ??
                const <NodeSummary>[])
          if (const {
            'TUIC',
            'VLESS',
            'HYSTERIA2',
          }.contains(node.protocol.toUpperCase()))
            node.tag,
      },
      super(const NodeProbeState());

  final ClientController _client;
  final _ProbeScope? _session;
  final Set<String> tags;
  int _generation = 0;

  bool get enabled => _session != null && tags.isNotEmpty;

  void cancel() {
    _generation++;
    state = NodeProbeState(delays: state.delays, result: '已停止测速');
  }

  // The caller decides whether to switch. Sidebar measurements never select a node.
  Future<String?> probe({String? single}) async {
    final session = _session;
    if (session == null ||
        !enabled ||
        state.busy ||
        _client.stoppingForExit ||
        _scope(_client.currentSnapshot) != session ||
        (single != null && !tags.contains(single))) {
      return null;
    }
    final generation = ++_generation;
    bool current() =>
        mounted &&
        generation == _generation &&
        _scope(_client.currentSnapshot) == session &&
        !_client.stoppingForExit;
    final targets = single == null ? tags.toList() : [single];
    final active = _client.currentSnapshot.activeNode;
    final delays = single == null ? <String, int?>{} : {...state.delays};
    state = NodeProbeState(
      delays: Map.unmodifiable(delays),
      testing: single == null,
      probingTag: single,
    );
    String? result;
    try {
      // Matches PROBE_BATCH_LIMIT in the Rust contract.
      const batchSize = 6;
      for (var i = 0; i < targets.length; i += batchSize) {
        final batch = targets.skip(i).take(batchSize).toList();
        final values = await _client.probeNodes(session.$1, batch);
        if (!current()) return null;
        for (final (k, tag) in batch.indexed) {
          delays[tag] = k < values.length ? values[k] : null;
        }
        if (i + batchSize < targets.length) {
          state = NodeProbeState(
            delays: Map.unmodifiable(delays),
            testing: true,
          );
        }
      }
      if (single != null) return null;
      String? best;
      for (final tag in targets) {
        final ms = delays[tag];
        if (ms != null &&
            (best == null ||
                ms < delays[best]! ||
                ms == delays[best] && tag == active)) {
          best = tag;
        }
      }
      result = best == null
          ? '没有节点返回延迟，保留当前节点'
          : '最低延迟 $best · ${delays[best]} ms';
      return best;
    } catch (e) {
      if (single != null) delays[single] = null;
      result = e is ClientError ? e.userMessage : '测速失败，请重试';
      return null;
    } finally {
      if (mounted && generation == _generation) {
        state = current()
            ? NodeProbeState(delays: Map.unmodifiable(delays), result: result)
            : const NodeProbeState();
      }
    }
  }
}
