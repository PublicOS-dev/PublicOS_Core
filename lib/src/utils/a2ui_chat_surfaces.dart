import 'dart:async';
import 'dart:ui' show ImageFilter;
import 'dart:convert';

import 'package:a2ui_core/a2ui_core.dart';
import 'package:a2ui_flutter/a2ui_flutter.dart';
import 'package:a2ui_flutter/basic_catalog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xmtp_plugin/codecs.dart' show A2uiContent;

/// One message of a chat, as [A2uiChatSurfaces.sync] needs it.
///
/// [surface] is the message's content when it is an A2UI payload (something an
/// agent sent to draw, or a press a person's app sent back), null for every
/// other message. [mine] and [at] say who sent it and when; [title] is a short
/// line for the surface a message creates (shown in the list of surfaces).
class A2uiChatItem {
  const A2uiChatItem({
    required this.key,
    this.surface,
    this.drawsBubble = true,
    this.mine = false,
    this.at,
    this.title,
  });

  final String key;
  final A2uiContent? surface;

  /// No longer read: a surface keeps its place whatever follows it.
  final bool drawsBubble;
  final bool mine;
  final DateTime? at;
  final String? title;
}

/// One line of a surface's history: a press, or a change the agent made.
class A2uiHistoryEntry {
  const A2uiHistoryEntry(this.text, {required this.mine, this.at});
  final String text;
  final bool mine;
  final DateTime? at;
}

/// The words the surfaces' own controls show. The apps pass their own.
class A2uiStrings {
  const A2uiStrings({
    this.popOut = 'Pop out',
    this.menu = 'Menu',
    this.backToSurface = 'Back',
    this.minimize = 'Minimize',
    this.close = 'Close',
    this.history = 'History',
    this.recent = 'Last 5',
    this.poppedOut = 'Popped out. Tap to bring it back.',
    this.holdToSend = 'Hold to send',
    this.sent = 'Sent',
    this.changed = 'Updated',
    this.pressed = 'Pressed',
  });

  final String popOut;
  final String menu;
  final String backToSurface;
  final String minimize;
  final String close;
  final String history;
  final String recent;
  final String poppedOut;
  final String holdToSend;
  final String sent;
  final String changed;
  final String pressed;
}

/// The colours of the surfaces' own controls and of the floating panel. The
/// apps pass their theme's; the defaults are the dark glass ones.
class A2uiStyle {
  const A2uiStyle({
    this.panel = const Color(0xEB0A0A0A),
    this.control = const Color(0xFF141414),
    this.card = const Color(0xFF222222),
    this.border = const Color(0x1AFFFFFF),
    this.borderStrong = const Color(0x33FFFFFF),
    this.fill = const Color(0x0AFFFFFF),
    this.ink = const Color(0xFFFFFFFF),
    this.inkDim = const Color(0x99FFFFFF),
    this.onInk = const Color(0xFF030303),
    this.shadow = const Color(0x80000000),
  });

  /// The floating panel's fill, drawn over a blur of the chat behind it.
  final Color panel;

  /// A round control's fill.
  final Color control;

  /// The fill of a Card on a surface: a tone lighter than the chat behind it.
  final Color card;
  final Color border;
  final Color borderStrong;

  /// The faint fill of a row or of the bot's side of the history.
  final Color fill;
  final Color ink;
  final Color inkDim;

  /// Text and icons drawn on [ink] (a selected tab, a primary button).
  final Color onInk;
  final Color shadow;
}

/// The A2UI surfaces of one open chat (`publicos.dev/a2ui`).
///
/// A surface is drawn once, where the message that created it sits in the
/// chat, with no bubble around it. Every later message for the same surface
/// changes it there and draws nothing of its own; a press a person sends back
/// draws nothing either. Both go into the surface's history.
///
/// A surface can be popped out: it then floats over the chat ([A2uiPopOutLayer])
/// with three controls: a menu (its history, and the last 5 surfaces of the
/// chat), minimize, and close, which puts it back in its place.
///
/// Call [sync] with the chat's messages whenever the list is built, skip the
/// messages [hides] names, and draw [bubbleFor] for the others. A press goes
/// out through [onSend].
class A2uiChatSurfaces extends ChangeNotifier {
  A2uiChatSurfaces({
    required this.onSend,
    this.onOpenUrl,
    this.strings = const A2uiStrings(),
    this.style = const A2uiStyle(),
  });

  /// A press on a surface, to send back as `publicos.dev/a2ui`.
  final void Function(A2uiContent content) onSend;

  /// A link a surface asks to open. Null = links do nothing.
  final void Function(Uri uri)? onOpenUrl;

  A2uiStrings strings;
  A2uiStyle style;

  final Map<String, _Bubble> _bubbles = {}; // home message key -> its surface
  final Map<String, String> _homeOf = {}; // message key -> home message key
  final Set<String> _hidden = {}; // messages that draw nothing of their own

  // The surface out of the flow (by its home message key): at most one.
  String? _popped;
  bool _minimized = false;

  /// The minimized bubble was dropped on the close target: nothing floats until
  /// the person pops a surface out again or the minimized one changes.
  bool _dismissed = false;

  /// The minimized surface changed since it was minimized: its bubble shows
  /// a "new" badge until it is opened.
  bool _changedWhileMin = false;

  /// The dismissed bubble has finished sinking away: it is not drawn.
  bool _minGone = false;

  /// Where the minimized bubble rests: which side edge, and how far down.
  bool _minLeft = false;
  double _minY = 10;

  /// Where the finger has it while it is being moved (its top left corner),
  /// and whether it is held by the close target.
  Offset? _minDrag;
  bool _minOverTarget = false;

  /// How far down the person dragged the floating panel.
  double _dragY = 0;
  bool _menuOpen = false;
  int _menuTab = 0;

  /// Works out which message draws which surface. Cheap when nothing changed.
  void sync(List<A2uiChatItem> items) {
    final plans = <String, _Plan>{}; // home key -> plan
    final planOf = <String, _Plan>{}; // surface id -> its plan
    final homeOf = <String, String>{};
    final hidden = <String>{};
    int seq = 0;

    for (final item in items) {
      seq++;
      final A2uiContent? content = item.surface;
      if (content == null) continue;
      if (content.isFromRenderer) {
        // A press: not a chat message, a line in its surface's history.
        hidden.add(item.key);
        for (final Map<String, dynamic> m in content.messages) {
          final Object? action = m['action'];
          if (action is! Map) continue;
          final _Plan? plan = planOf['${action['surfaceId']}'];
          if (plan == null) continue;
          plan.history.add(A2uiHistoryEntry(_pressText(action), mine: item.mine, at: item.at));
          plan.touched = seq;
        }
        continue;
      }
      final List<String> ids = content.surfaceIds;
      final String surfaceId = ids.isEmpty ? '' : ids.first;
      final source = _Source(item.key, content.messages);
      final bool creates = content.messages.any((m) => m.containsKey('createSurface'));
      _Plan? plan = planOf[surfaceId];
      if (plan == null) {
        plan = _Plan(item.key, surfaceId, item.title);
        plans[item.key] = plan;
        planOf[surfaceId] = plan;
        homeOf[item.key] = item.key;
        plan.history.add(A2uiHistoryEntry(strings.sent, mine: false, at: item.at));
      } else {
        // A later message for a surface already in the chat: it changes that
        // surface where it sits. One that creates it again starts it over.
        hidden.add(item.key);
        homeOf[item.key] = plan.home;
        if (creates) plan.sources.clear();
        plan.history.add(A2uiHistoryEntry(strings.changed, mine: false, at: item.at));
      }
      plan.sources.add(source);
      plan.touched = seq;
    }

    _homeOf
      ..clear()
      ..addAll(homeOf);
    _hidden
      ..clear()
      ..addAll(hidden);
    _bubbles.removeWhere((home, bubble) {
      if (plans.containsKey(home)) return false;
      bubble.dispose();
      return true;
    });
    for (final plan in plans.values) {
      final _Bubble? old = _bubbles[plan.home];
      if (old != null && old.continues(plan)) {
        final List<_Source> fresh = plan.sources.sublist(old.fed);
        old.feed(fresh);
        // A change to the minimized surface brings its bubble back, badged.
        if (fresh.isNotEmpty && plan.home == _popped && _minimized) {
          _changedWhileMin = true;
          _dismissed = false;
          _minGone = false;
        }
        old.plan = plan;
      } else {
        old?.dispose();
        _bubbles[plan.home] = _Bubble(this, plan)..feed(plan.sources);
      }
    }
    if (_popped != null && !_bubbles.containsKey(_popped)) _close();
    notifyListeners();
  }

  String _pressText(Map<Object?, Object?> action) {
    final Object? said = action['userMessage'];
    if (said is String && said.trim().isNotEmpty) return said.trim();
    final Object? context = action['context'];
    final String values = context is Map && context.isNotEmpty ? ' ${jsonEncode(context)}' : '';
    return '${strings.pressed}: ${action['name']}$values';
  }

  /// What the message [key] draws: its surface, or null when it draws nothing
  /// of its own (see [hides]).
  Widget? bubbleFor(String key, {required Widget Function() whenEmpty}) {
    if (_homeOf[key] != key) return null;
    return _InlineSurface(owner: this, home: key, whenEmpty: whenEmpty);
  }

  /// True when the message [key] draws nothing in the chat: it changed a
  /// surface that is already there, or it is a press.
  bool hides(String key) => _hidden.contains(key);

  /// The older name of [hides].
  bool updatedInPlace(String key) => hides(key);

  void _popOut(String home) {
    _popped = home;
    _dragY = 0;
    _minimized = false;
    _menuOpen = false;
    _resetMin();
    notifyListeners();
  }

  void _resetMin() {
    _dismissed = false;
    _minGone = false;
    _changedWhileMin = false;
    _minDrag = null;
    _minOverTarget = false;
  }

  /// The minimized bubble opens back into the panel.
  void _expand() {
    _minimized = false;
    _resetMin();
  }

  void _set(VoidCallback change) {
    change();
    notifyListeners();
  }

  void _close() {
    _popped = null;
    _minimized = false;
    _menuOpen = false;
    _resetMin();
  }

  @override
  void dispose() {
    for (final bubble in _bubbles.values) {
      bubble.dispose();
    }
    _bubbles.clear();
    _homeOf.clear();
    _hidden.clear();
    super.dispose();
  }
}

class _Source {
  const _Source(this.key, this.messages);
  final String key;
  final List<Map<String, dynamic>> messages;
}

class _Plan {
  _Plan(this.home, this.surfaceId, this.title);
  final String home;
  final String surfaceId;
  final String? title;
  final List<_Source> sources = [];
  final List<A2uiHistoryEntry> history = [];
  int touched = 0;
}

/// One drawn surface: its own renderer, fed the messages that make it up.
class _Bubble {
  _Bubble(this._owner, this.plan) {
    _processor = MessageProcessor<ComponentImplementation>(
      catalogs: [_catalog()],
      unifiedOutbound: true,
      outboundListener: _toAgent,
    );
    _processor.model.onSurfaceCreated.subscribe(surfaces.add);
    _processor.model.onSurfaceDeleted.subscribe((id) => surfaces.removeWhere((s) => s.id == id));
  }

  final A2uiChatSurfaces _owner;
  _Plan plan;
  late final MessageProcessor<ComponentImplementation> _processor;
  final List<SurfaceModel<ComponentImplementation>> surfaces = [];
  final List<String> _keys = [];
  final GlobalKey inlineKey = GlobalKey();
  double inlineHeight = 72;
  bool _feeding = false;

  int get fed => _keys.length;

  /// Google's basic catalog with one part replaced: the Button. A button whose
  /// action is an event (it goes to the agent) fires on a hold, so a slip of
  /// the finger costs nothing; any other button is Google's, on a tap.
  CatalogImplementation _catalog() {
    final api = BasicCatalog.v1_0(openUrl: (uri) => _owner.onOpenUrl?.call(uri));
    final ComponentImplementation stock = BasicComponents.button;
    return CatalogImplementation(
      id: BasicCatalog.v1_0Id,
      components: [
        for (final ComponentImplementation c in BasicComponents.all)
          if (c.name == 'Button')
            ComponentImplementation(
              name: stock.name,
              schema: stock.schema,
              allowedParents: stock.allowedParents,
              allowedChildren: stock.allowedChildren,
              builder: _buildButton,
            )
          else if (c.name == 'Modal')
            ComponentImplementation(
              name: c.name,
              schema: c.schema,
              allowedParents: c.allowedParents,
              allowedChildren: c.allowedChildren,
              // Google's Modal, told which component is its trigger.
              builder: (context, node, props, buildChild) => _ModalTrigger(
                id: props.child('trigger')?.componentId,
                child: c.builder(context, node, props, buildChild),
              ),
            )
          else if (c.name == 'Card')
            ComponentImplementation(
              name: c.name,
              schema: c.schema,
              allowedParents: c.allowedParents,
              allowedChildren: c.allowedChildren,
              builder: _buildCard,
            )
          else
            c,
      ],
      functions: api.functions.values.toList(),
      schemaId: api.schemaId,
      title: api.title,
      description: api.description,
      protocolVersion: api.protocolVersion,
      instructions: api.instructions,
      definitions: api.definitions,
    );
  }

  Widget _buildButton(
    BuildContext context,
    ComponentNode<ComponentImplementation> node,
    ComponentProps props,
    ChildWidgetBuilder buildChild,
  ) {
    final Object? raw = node.context?.componentModel.properties['action'];
    if (raw is! Map || raw['event'] is! Map) {
      return BasicComponents.button.builder(context, node, props, buildChild);
    }
    final ComponentNode<ComponentImplementation>? child = props.child('child');
    // A Modal's trigger only opens the sheet, on a tap (the Modal sees the
    // tap itself). A Button must carry an action, so its trigger has one,
    // but that event is noise: it is never sent, and there is nothing to hold.
    final bool opensSheet = _ModalTrigger.idOf(context) == node.componentId;
    final NodeAction? action = props.isValid ? props.action('action') : null;
    return A2uiHoldButton(
      variant: props.string('variant'),
      hint: _owner.strings.holdToSend,
      style: _owner.style,
      tapOnly: opensSheet,
      onFire: action == null ? null : (opensSheet ? () {} : () => unawaited(action())),
      child: child == null ? const SizedBox.shrink() : buildChild(child),
    );
  }

  /// True when [plan] is this surface plus, at most, newer messages.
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
    if (_feeding) return;
    try {
      final content = A2uiContent.fromJson(
        Map<String, dynamic>.from(RendererToAgentMessagePayload.of(message).toJson() as Map),
      );
      if (content.messages.any((m) => m.containsKey('action'))) _owner.onSend(content);
    } catch (e) {
      debugPrint('[a2ui] a press could not be sent: $e');
    }
  }

  /// A Card. The frame around a surface is always ours ([A2uiChatSurfaces]
  /// draws the same one in the chat and in the floating panel), so a Card at
  /// the root draws only its child: one frame outside, never two. A Card
  /// inside keeps its own edge, so a card in a card reads the same in both
  /// places.
  Widget _buildCard(
    BuildContext context,
    ComponentNode<ComponentImplementation> node,
    ComponentProps props,
    ChildWidgetBuilder buildChild,
  ) {
    final ComponentNode<ComponentImplementation>? child = props.child('child');
    final Widget inner = Padding(
      padding: const EdgeInsets.all(8),
      child: child == null ? null : buildChild(child),
    );
    if (node.componentId == 'root') return inner;
    final A2uiStyle s = _owner.style;
    return Card(
      color: s.card,
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.transparent,
      elevation: 0,
      margin: const EdgeInsets.symmetric(vertical: 4),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: s.borderStrong),
      ),
      child: inner,
    );
  }

  /// The surface itself. One widget per surface, whose state moves with it
  /// between its place in the chat and the floating panel.
  Widget widget() => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final surface in surfaces) A2uiSurface(key: GlobalObjectKey(surface), surface: surface),
        ],
      );

  void dispose() => _processor.dispose();
}

/// Marks the part of a surface drawn by one Modal, and names its trigger.
class _ModalTrigger extends InheritedWidget {
  const _ModalTrigger({required this.id, required super.child});

  final String? id;

  static String? idOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_ModalTrigger>()?.id;

  @override
  bool updateShouldNotify(_ModalTrigger old) => old.id != id;
}

/// A round control that floats beside a surface.
Widget _round(A2uiStyle s, IconData icon, String tip, VoidCallback onPressed, {bool on = false}) => Tooltip(
      message: tip,
      child: Material(
        color: on ? s.ink : s.control,
        shape: CircleBorder(side: BorderSide(color: on ? s.ink : s.borderStrong)),
        elevation: 4,
        shadowColor: s.shadow,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: SizedBox(
            width: 34,
            height: 34,
            child: Icon(icon, size: 18, color: on ? s.onInk : s.ink),
          ),
        ),
      ),
    );

/// A surface where it sits in the chat: in the same frame as the floating
/// panel (a Card at its root draws none of its own), with one round control
/// above its top right corner. While it is popped out, a dashed
/// outline keeps its place.
class _InlineSurface extends StatelessWidget {
  const _InlineSurface({required this.owner, required this.home, required this.whenEmpty});

  final A2uiChatSurfaces owner;
  final String home;
  final Widget Function() whenEmpty;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: owner,
        builder: (context, _) {
          final _Bubble? bubble = owner._bubbles[home];
          if (bubble == null || bubble.surfaces.isEmpty) return whenEmpty();
          // Minimized, the surface is back in its place, as if closed.
          if (owner._popped == home && !owner._minimized) {
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => owner._set(owner._close),
              child: SizedBox(
                height: bubble.inlineHeight.clamp(56.0, 4000.0),
                child: CustomPaint(
                  painter: _DashedBorder(color: owner.style.borderStrong, radius: 16),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(
                        owner.strings.poppedOut,
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12, color: owner.style.inkDim),
                      ),
                    ),
                  ),
                ),
              ),
            );
          }
          return Column(
            key: bubble.inlineKey,
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.only(right: 4, bottom: 4),
                  child: _round(owner.style, Icons.open_in_new, owner.strings.popOut, () {
                    final RenderObject? box = bubble.inlineKey.currentContext?.findRenderObject();
                    if (box is RenderBox && box.hasSize) bubble.inlineHeight = box.size.height;
                    owner._popOut(home);
                  }),
                ),
              ),
              // A tall surface stops at 80% of the screen and scrolls inside.
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
                // The same frame as the floating panel: one frame outside,
                // whether or not the surface starts with a Card.
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: owner.style.card,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: owner.style.border),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    // At its top or bottom edge, the rest of the move goes to
                    // the chat: the finger keeps scrolling the conversation.
                    child: NotificationListener<OverscrollNotification>(
                      onNotification: (n) {
                        if (n.depth != 0 || n.metrics.axis != Axis.vertical) return false;
                        final ScrollPosition? chat = Scrollable.maybeOf(context)?.position;
                        if (chat == null) return false;
                        if (n.dragDetails != null) {
                          chat.jumpTo((chat.pixels + n.overscroll).clamp(chat.minScrollExtent, chat.maxScrollExtent));
                        } else if (n.velocity != 0) {
                          // A fling that reached the edge carries on in the chat.
                          chat.animateTo(
                            (chat.pixels + n.velocity * 0.25).clamp(chat.minScrollExtent, chat.maxScrollExtent),
                            duration: const Duration(milliseconds: 350),
                            curve: Curves.decelerate,
                          );
                        }
                        return true;
                      },
                      child: SingleChildScrollView(
                        // Clamping on every platform: a bouncing edge would
                        // keep the move for itself.
                        physics: const ClampingScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(6, 8, 6, 8),
                        child: bubble.widget(),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      );
}

/// The popped-out surface of a chat, floating over the message list. Put it in
/// the Stack that holds the list; it draws nothing while no surface is out.
class A2uiPopOutLayer extends StatelessWidget {
  const A2uiPopOutLayer({super.key, required this.surfaces});

  final A2uiChatSurfaces surfaces;

  @override
  Widget build(BuildContext context) => Positioned.fill(
        child: ListenableBuilder(
          listenable: surfaces,
          builder: (context, _) {
            final A2uiChatSurfaces o = surfaces;
            final _Bubble? bubble = o._popped == null ? null : o._bubbles[o._popped];
            if (bubble == null) return const SizedBox.shrink();
            final void Function(VoidCallback) set = o._set;
            final A2uiStyle s = o.style;

            if (o._minimized) {
              // Dropped on the close target and gone: nothing floats until a
              // surface is popped out again or this one changes.
              if (o._minGone) return const SizedBox.shrink();
              return LayoutBuilder(builder: (context, box) => _minimizedBubble(o, box));
            }
            return LayoutBuilder(
              builder: (context, box) {
                // The panel moves up and down only: it takes the full width.
                final double maxDrag = (box.maxHeight - 200).clamp(0.0, double.infinity);
                final double dragY = o._dragY.clamp(0.0, maxDrag);
                // Several moves can arrive between two frames: add to the stored
                // value, not to the one this build read.
                void drag(DragUpdateDetails d) =>
                    set(() => o._dragY = (o._dragY + d.delta.dy).clamp(0.0, maxDrag));
                final Widget handle = GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragUpdate: drag,
                  child: SizedBox(
                    height: 22,
                    child: Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        decoration: BoxDecoration(color: s.borderStrong, borderRadius: BorderRadius.circular(2)),
                      ),
                    ),
                  ),
                );
                return Align(
              alignment: Alignment.topCenter,
              child: Padding(
                padding: EdgeInsets.fromLTRB(8, 6 + dragY, 8, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // The controls float above the top right corner.
                    Padding(
                      padding: const EdgeInsets.only(right: 4, bottom: 6),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          _round(
                            s,
                            o._menuOpen ? Icons.arrow_back : Icons.menu,
                            o._menuOpen ? o.strings.backToSurface : o.strings.menu,
                            () => set(() => o._menuOpen = !o._menuOpen),
                            on: o._menuOpen,
                          ),
                          const SizedBox(width: 10),
                          _round(s, Icons.remove, o.strings.minimize, () => set(() => o._minimized = true)),
                          const SizedBox(width: 10),
                          _round(s, Icons.close, o.strings.close, () => set(o._close)),
                        ],
                      ),
                    ),
                    Flexible(
                      // Glass: the chat behind shows through, blurred. At most
                      // 80% of the screen high; past that it scrolls inside.
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
                        child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          boxShadow: [BoxShadow(color: s.shadow, blurRadius: 24, offset: const Offset(0, 8))],
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(16),
                          child: BackdropFilter(
                            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                            child: Material(
                              // The surface is the container: the panel takes a
                              // Card's own tone.
                              color: s.card.withValues(alpha: 0.94),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                                side: BorderSide(color: s.border),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  handle,
                                  Flexible(
                                    child: Stack(
                          children: [
                            // Kept in the tree while the menu is open, so what
                            // the person typed or opened on it is still there
                            // on the way back.
                            Offstage(
                              offstage: o._menuOpen,
                              child: SingleChildScrollView(
                                padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                                child: bubble.widget(),
                              ),
                            ),
                            if (o._menuOpen) SizedBox(height: 360, child: _menu(o, bubble, set)),
                          ],
                        ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      ),
                    ),
                  ],
                ),
              ),
            );
              },
            );
          },
        ),
      );

  static const double _bubble = 52;
  static const double _edge = 10;

  /// The minimized surface: a round bubble the person moves freely. Let go, it
  /// slides to the nearer side edge. While it is dragged a close target shows
  /// at the bottom centre; near it the bubble snaps in, and dropped there it
  /// sinks away (the surface is already back in its place in the chat).
  Widget _minimizedBubble(A2uiChatSurfaces o, BoxConstraints box) {
    final A2uiStyle s = o.style;
    final void Function(VoidCallback) set = o._set;
    final double w = box.maxWidth, h = box.maxHeight;
    final double maxX = (w - _bubble - _edge).clamp(_edge, double.infinity);
    final double maxY = (h - _bubble - _edge).clamp(_edge, double.infinity);
    final Offset target = Offset(w / 2, h - 56); // the close target's centre
    final Offset rest = Offset(o._minLeft ? _edge : maxX, o._minY.clamp(_edge, maxY));

    Offset at; // the bubble's top left corner
    if (o._dismissed) {
      at = Offset(target.dx - _bubble / 2, h + 24);
    } else if (o._minOverTarget) {
      at = target - const Offset(_bubble / 2, _bubble / 2);
    } else {
      at = o._minDrag ?? rest;
    }
    // It follows the finger at once; every other move is a short slide.
    final bool following = o._minDrag != null && !o._minOverTarget;

    void move(DragUpdateDetails d) => set(() {
          final Offset from = o._minDrag ?? rest;
          final Offset to = Offset(
            (from.dx + d.delta.dx).clamp(0.0, (w - _bubble).clamp(0.0, double.infinity)),
            (from.dy + d.delta.dy).clamp(0.0, (h - _bubble).clamp(0.0, double.infinity)),
          );
          o._minDrag = to;
          final bool over = (to + const Offset(_bubble / 2, _bubble / 2) - target).distance < 76;
          if (over != o._minOverTarget) HapticFeedback.selectionClick();
          o._minOverTarget = over;
        });

    void drop(DragEndDetails d) => set(() {
          final Offset from = o._minDrag ?? rest;
          if (o._minOverTarget) {
            o._dismissed = true;
            o._changedWhileMin = false;
          } else {
            // A flick carries it to the side it was thrown at.
            final double x = from.dx + _bubble / 2 + d.velocity.pixelsPerSecond.dx * 0.15;
            o._minLeft = x < w / 2;
            o._minY = from.dy;
          }
          o._minDrag = null;
          o._minOverTarget = false;
        });

    final bool dragging = o._minDrag != null;
    return Stack(
      clipBehavior: Clip.hardEdge,
      children: [
        // The close target, only while the bubble is being moved.
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          height: 150,
          child: IgnorePointer(
            child: AnimatedOpacity(
              opacity: dragging ? 1 : 0,
              duration: const Duration(milliseconds: 160),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [s.shadow.withValues(alpha: 0), s.shadow.withValues(alpha: 0.75)],
                  ),
                ),
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 56 - 30),
                    child: AnimatedScale(
                      scale: o._minOverTarget ? 1.25 : 1,
                      duration: const Duration(milliseconds: 140),
                      child: Container(
                        width: 60,
                        height: 60,
                        decoration: BoxDecoration(
                          color: s.control,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(Icons.close, color: s.ink, size: 24),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        AnimatedPositioned(
          left: at.dx,
          top: at.dy,
          duration: following ? Duration.zero : const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          onEnd: () {
            if (o._dismissed && !o._minGone) set(() => o._minGone = true);
          },
          child: GestureDetector(
            onPanStart: (_) => set(() => o._minDrag = rest),
            onPanUpdate: move,
            onPanEnd: drop,
            onPanCancel: () => set(() {
              o._minDrag = null;
              o._minOverTarget = false;
            }),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Material(
                  color: s.ink,
                  shape: const CircleBorder(),
                  elevation: 8,
                  shadowColor: s.shadow,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => set(o._expand),
                    child: SizedBox(
                      width: _bubble,
                      height: _bubble,
                      child: Icon(Icons.widgets_outlined, color: s.onInk),
                    ),
                  ),
                ),
                // The surface changed while minimized.
                if (o._changedWhileMin)
                  Positioned(
                    top: -4,
                    right: -4,
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          color: Colors.redAccent,
                          shape: BoxShape.circle,
                          border: Border.all(color: s.card, width: 2),
                        ),
                        child: const Icon(Icons.notifications, size: 12, color: Colors.white),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  static String _clock(DateTime? t) => t == null
      ? ''
      : '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  /// The menu of the panel: this surface's history, and the last 5 surfaces.
  Widget _menu(A2uiChatSurfaces o, _Bubble shown, void Function(VoidCallback) set) {
    final List<_Bubble> recent = o._bubbles.values.where((b) => b.surfaces.isNotEmpty).toList()
      ..sort((a, b) => b.plan.touched.compareTo(a.plan.touched));
    final A2uiStyle s = o.style;
    Widget tab(int index, String label) => Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => set(() => o._menuTab = index),
            child: Container(
              height: 36,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: o._menuTab == index ? s.ink : Colors.transparent,
                borderRadius: BorderRadius.circular(18),
              ),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: o._menuTab == index ? s.onInk : s.inkDim,
                ),
              ),
            ),
          ),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              color: s.fill,
              border: Border.all(color: s.border),
            ),
            child: Row(children: [tab(0, o.strings.history), tab(1, o.strings.recent)]),
          ),
        ),
        Expanded(
          child: o._menuTab == 0
              ? ListView(
                  padding: const EdgeInsets.fromLTRB(10, 4, 10, 16),
                  children: [
                    for (final A2uiHistoryEntry e in shown.plan.history)
                      Align(
                        alignment: e.mine ? Alignment.centerRight : Alignment.centerLeft,
                        child: Container(
                          margin: const EdgeInsets.only(bottom: 6),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          constraints: const BoxConstraints(maxWidth: 280),
                          decoration: BoxDecoration(
                            color: e.mine ? s.ink : s.fill,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                e.text,
                                style: TextStyle(fontSize: 13, color: e.mine ? s.onInk : s.ink),
                              ),
                              if (e.at != null)
                                Text(
                                  _clock(e.at),
                                  style: TextStyle(fontSize: 10, color: e.mine ? s.onInk.withValues(alpha: 0.54) : s.inkDim),
                                ),
                            ],
                          ),
                        ),
                      ),
                  ],
                )
              : ListView(
                  padding: const EdgeInsets.only(bottom: 16),
                  children: [
                    for (final _Bubble b in recent.take(5))
                      InkWell(
                        // Picking one shows it, as it is now.
                        onTap: () => set(() {
                          o._popped = b.plan.home;
                          o._menuOpen = false;
                        }),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          child: Row(
                            children: [
                              Icon(
                                b == shown ? Icons.radio_button_checked : Icons.widgets_outlined,
                                size: 18,
                                color: s.inkDim,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      (b.plan.title ?? '').trim().isEmpty ? b.plan.surfaceId : b.plan.title!.trim(),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 14, color: s.ink),
                                    ),
                                    Text(
                                      b.plan.history.isEmpty ? '' : _clock(b.plan.history.last.at),
                                      style: TextStyle(fontSize: 11, color: s.inkDim),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
        ),
      ],
    );
  }
}

/// A button that fires when held for half a second, like the old bot menus:
/// a fill sweeps across while the finger is down, and lifting early sends
/// nothing (the label shows [hint] for a moment instead).
class A2uiHoldButton extends StatefulWidget {
  const A2uiHoldButton({
    super.key,
    required this.child,
    required this.hint,
    this.variant,
    this.onFire,
    this.tapOnly = false,
    this.style = const A2uiStyle(),
  });

  final Widget child;
  final String hint;
  final String? variant;
  final A2uiStyle style;

  /// Drawn the same, but it takes no gesture of its own: for a button whose
  /// tap is handled around it (a Modal's trigger).
  final bool tapOnly;

  /// Null while one of the button's checks fails: it is drawn dimmed.
  final VoidCallback? onFire;

  @override
  State<A2uiHoldButton> createState() => _A2uiHoldButtonState();
}

class _A2uiHoldButtonState extends State<A2uiHoldButton> with SingleTickerProviderStateMixin {
  late final AnimationController _fill =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 500));
  Timer? _hintTimer;
  bool _hint = false;

  @override
  void dispose() {
    _hintTimer?.cancel();
    _fill.dispose();
    super.dispose();
  }

  void _liftedEarly() {
    _fill.reverse();
    _hintTimer?.cancel();
    setState(() => _hint = true);
    _hintTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _hint = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final bool enabled = widget.onFire != null;
    final bool primary = widget.variant == 'primary';
    final A2uiStyle s = widget.style;
    // Dimmed, a primary button loses its fill: a grey slab reads as "pressed".
    final bool filled = primary && enabled;
    final Color ink = !enabled ? s.inkDim : (primary ? s.onInk : s.ink);
    // A borderless button reads as a row of a list: its label starts at the
    // left, short or long. The others centre theirs.
    final bool row = widget.variant == 'borderless';
    final bool holds = enabled && !widget.tapOnly;
    return Opacity(
      opacity: enabled ? 1 : 0.6,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPressDown: holds
            ? (_) {
                HapticFeedback.selectionClick();
                _fill.forward(from: 0);
              }
            : null,
        onLongPress: holds
            ? () {
                HapticFeedback.mediumImpact();
                widget.onFire!();
                _fill.reverse();
              }
            : null,
        onLongPressCancel: holds ? _liftedEarly : null,
        onLongPressUp: holds ? () => _fill.reverse() : null,
        child: Container(
          constraints: const BoxConstraints(minHeight: 40),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: filled ? s.ink : Colors.transparent,
            borderRadius: BorderRadius.circular(20),
            border: widget.variant == 'borderless' || filled
                ? null
                : Border.all(color: enabled ? s.inkDim : s.borderStrong),
          ),
          child: Stack(
            alignment: row ? Alignment.centerLeft : Alignment.center,
            children: [
              Positioned.fill(
                child: AnimatedBuilder(
                  animation: _fill,
                  builder: (context, _) => FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: _fill.value,
                    child: ColoredBox(color: ink.withValues(alpha: 0.28)),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: DefaultTextStyle.merge(
                  style: TextStyle(color: ink, fontWeight: FontWeight.w500),
                  textAlign: row ? TextAlign.start : TextAlign.center,
                  child: IconTheme.merge(
                    data: IconThemeData(color: ink),
                    child: _hint ? Text(widget.hint) : widget.child,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A rounded rectangle drawn with a dashed line.
class _DashedBorder extends CustomPainter {
  const _DashedBorder({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final Paint paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final Path outline = Path()
      ..addRRect(RRect.fromRectAndRadius((Offset.zero & size).deflate(0.6), Radius.circular(radius)));
    for (final metric in outline.computeMetrics()) {
      for (double d = 0; d < metric.length; d += 10) {
        canvas.drawPath(metric.extractPath(d, (d + 6).clamp(0.0, metric.length)), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorder old) => old.color != color || old.radius != radius;
}
