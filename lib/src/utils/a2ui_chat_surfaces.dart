import 'package:a2ui_core/a2ui_core.dart';
import 'package:a2ui_flutter/a2ui_flutter.dart';
import 'package:a2ui_flutter/basic_catalog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:xmtp_plugin/codecs.dart' show A2uiContent;

/// One message of a chat, as [A2uiChatSurfaces.sync] needs it.
///
/// [surface] is the message's content when it is an A2UI payload from an agent
/// (something to draw), null for every other message. [drawsBubble] is false for
/// a message that shows no bubble of its own (a reaction, a read receipt).
class A2uiChatItem {
  const A2uiChatItem({required this.key, this.surface, this.drawsBubble = true});

  final String key;
  final A2uiContent? surface;
  final bool drawsBubble;
}

/// The A2UI surfaces of one open chat (`publicos.dev/a2ui`).
///
/// An agent's surface is drawn in the bubble of the message that created it. A
/// later message for the same surface updates that bubble in place **only while
/// it is still the last bubble of the chat**. Once another bubble follows it
/// (anyone's message; reactions do not count), an update is drawn as a new
/// surface where it arrived, and the earlier one stays as it was and no longer
/// takes presses.
///
/// Call [sync] with the chat's messages whenever the list is built, then
/// [bubbleFor] for each A2UI message. A press goes out through [onSend].
class A2uiChatSurfaces {
  A2uiChatSurfaces({required this.onSend, this.onOpenUrl});

  /// A press on a surface, to send back as `publicos.dev/a2ui`.
  final void Function(A2uiContent content) onSend;

  /// A link a surface asks to open. Null = links do nothing.
  final void Function(Uri uri)? onOpenUrl;

  final Map<String, _Bubble> _bubbles = {}; // home message key -> its bubble
  final Map<String, String> _homeOf = {}; // message key -> home message key

  /// Works out which message draws which surface. Cheap when nothing changed.
  void sync(List<A2uiChatItem> items) {
    final plans = <String, _Plan>{}; // home key -> plan
    final lastOf = <String, _Plan>{}; // surface id -> its newest plan
    final history = <String, List<_Source>>{}; // surface id -> every payload so far
    final homeOf = <String, String>{};
    String? lastBubbleKey;

    for (final item in items) {
      final A2uiContent? content = item.surface;
      if (content == null || content.isFromRenderer) {
        if (item.drawsBubble) lastBubbleKey = item.key;
        continue;
      }
      final List<String> ids = content.surfaceIds;
      final String surfaceId = ids.isEmpty ? '' : ids.first;
      final source = _Source(item.key, content.messages);
      final bool creates = content.messages.any((m) => m.containsKey('createSurface'));
      final _Plan? prev = lastOf[surfaceId];
      if (!creates && prev != null && lastBubbleKey == prev.home) {
        prev.sources.add(source); // still the last bubble: updated in place
        homeOf[item.key] = prev.home;
      } else {
        final plan = _Plan(item.key, surfaceId, [
          if (!creates) ...?history[surfaceId],
          source,
        ]);
        plans[item.key] = plan;
        lastOf[surfaceId] = plan;
        homeOf[item.key] = item.key;
        lastBubbleKey = item.key;
      }
      (history[surfaceId] ??= []).add(source);
    }

    _homeOf
      ..clear()
      ..addAll(homeOf);
    final Set<String> current = {for (final p in lastOf.values) p.home};
    _bubbles.removeWhere((home, bubble) {
      if (plans.containsKey(home)) return false;
      bubble.dispose();
      return true;
    });
    for (final plan in plans.values) {
      final _Bubble? old = _bubbles[plan.home];
      if (old != null && old.continues(plan)) {
        old.feed(plan.sources.sublist(old.fed));
      } else {
        old?.dispose();
        _bubbles[plan.home] = _Bubble(this)..feed(plan.sources);
      }
      _bubbles[plan.home]!.live = current.contains(plan.home);
    }
  }

  /// What the message [key] draws: its surface, or null when it only updated an
  /// earlier bubble in place (the message itself shows nothing).
  Widget? bubbleFor(String key, {required Widget Function() whenEmpty}) {
    if (_homeOf[key] != key) return null;
    final _Bubble? bubble = _bubbles[key];
    if (bubble == null || bubble.surfaces.isEmpty) return whenEmpty();
    final Widget column = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final surface in bubble.surfaces)
          A2uiSurface(key: ObjectKey(surface), surface: surface),
      ],
    );
    if (bubble.live) return column;
    // A newer bubble took this surface over: shown as it was, not pressable.
    return IgnorePointer(child: Opacity(opacity: 0.6, child: column));
  }

  /// True when the message [key] only updated an earlier bubble.
  bool updatedInPlace(String key) => _homeOf.containsKey(key) && _homeOf[key] != key;

  void dispose() {
    for (final bubble in _bubbles.values) {
      bubble.dispose();
    }
    _bubbles.clear();
    _homeOf.clear();
  }
}

class _Source {
  const _Source(this.key, this.messages);
  final String key;
  final List<Map<String, dynamic>> messages;
}

class _Plan {
  _Plan(this.home, this.surfaceId, this.sources);
  final String home;
  final String surfaceId;
  final List<_Source> sources;
}

/// One drawn surface: its own renderer, fed the messages that make it up.
class _Bubble {
  _Bubble(this._owner) {
    _processor = MessageProcessor<ComponentImplementation>(
      catalogs: [
        basicCatalog(openUrl: (uri) => _owner.onOpenUrl?.call(uri)),
      ],
      unifiedOutbound: true,
      outboundListener: _toAgent,
    );
    _processor.model.onSurfaceCreated.subscribe(surfaces.add);
    _processor.model.onSurfaceDeleted.subscribe((id) => surfaces.removeWhere((s) => s.id == id));
  }

  final A2uiChatSurfaces _owner;
  late final MessageProcessor<ComponentImplementation> _processor;
  final List<SurfaceModel<ComponentImplementation>> surfaces = [];
  final List<String> _keys = [];
  bool live = true;
  bool _feeding = false;

  int get fed => _keys.length;

  /// True when [plan] is this bubble plus, at most, newer messages.
  bool continues(_Plan plan) {
    if (plan.sources.length < _keys.length) return false;
    for (int i = 0; i < _keys.length; i++) {
      if (plan.sources[i].key != _keys[i]) return false;
    }
    return true;
  }

  void feed(List<_Source> sources) {
    _feeding = true;
    for (final source in sources) {
      _keys.add(source.key);
      try {
        _processor.processMessages(source.messages);
      } on A2uiError catch (e) {
        debugPrint('[a2ui] refused [${e.code}] ${e.message}');
      } catch (e) {
        debugPrint('[a2ui] could not draw: $e');
      }
    }
    _feeding = false;
  }

  /// What the renderer wants to tell the agent. Only a person's press is sent:
  /// an error raised while drawing stays here (a chat is drawn again on every
  /// open, and the agent must not get the same error each time).
  void _toAgent(RendererToAgentMessage message) {
    if (_feeding || !live) return;
    try {
      final content = A2uiContent.fromJson(
        Map<String, dynamic>.from(RendererToAgentMessagePayload.of(message).toJson() as Map),
      );
      if (content.messages.any((m) => m.containsKey('action'))) _owner.onSend(content);
    } catch (e) {
      debugPrint('[a2ui] a press could not be sent: $e');
    }
  }

  void dispose() => _processor.dispose();
}
