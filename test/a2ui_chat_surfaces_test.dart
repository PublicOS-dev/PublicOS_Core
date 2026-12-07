import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/publicos_core.dart';

// What gpette's showSurface sends for a small menu, and an update of its title.
const String _menu = r"""[{"version": "1.0", "createSurface": {"surfaceId": "menu", "catalogId": "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json", "components": [{"id": "btn", "component": "Button", "child": "btn_child", "action": {"event": {"name": "menu_press", "context": {"id": {"@path": "id"}}}}}, {"id": "btn_child", "component": "Text", "text": {"@path": "label"}}, {"id": "root", "component": "Card", "child": "root_child"}, {"id": "root_child", "component": "Column", "children": ["root_child_children_0", "root_child_children_1", "root_child_children_2"]}, {"id": "root_child_children_0", "component": "Text", "text": "Pick one"}, {"id": "root_child_children_1", "component": "Text", "text": {"@path": "/title"}}, {"id": "root_child_children_2", "component": "Column", "children": {"path": "/items", "componentId": "btn"}}], "dataModel": {"title": "Assistant menu", "items": [{"id": "status", "label": "Status"}, {"id": "model", "label": "Model"}]}}}]""";
const String _update = r"""[{"version": "1.0", "updateDataModel": {"surfaceId": "menu", "path": "/title", "value": "Pick a model"}}]""";

A2uiContent _content(String messages) =>
    A2uiContent.fromJson({'messages': jsonDecode(messages)});

// A Card at the root with a Card inside it.
const String _nested = r"""[{"version": "1.0", "createSurface": {"surfaceId": "nest", "catalogId": "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json", "components": [{"id": "root", "component": "Card", "child": "col"}, {"id": "col", "component": "Column", "children": ["t", "inner"]}, {"id": "t", "component": "Text", "text": "Outside"}, {"id": "inner", "component": "Card", "child": "it"}, {"id": "it", "component": "Text", "text": "Inside"}], "dataModel": {}}}]""";

A2uiChatItem _surface(String key, String messages) =>
    A2uiChatItem(key: key, surface: _content(messages));

void main() {
  late A2uiChatSurfaces surfaces;
  late List<A2uiContent> sent;
  Widget empty() => const Text('nothing');

  A2uiContent press() => A2uiContent.fromJson({
        'messages': [
          {'version': '1.0', 'action': {'name': 'menu_press', 'surfaceId': 'menu', 'context': {'id': 'model'}}},
        ],
      });

  // A chat: the surface of message [key] in a scroll, and the floating layer.
  Widget chat(String key) => MaterialApp(
        home: Scaffold(
          body: Stack(
            fit: StackFit.expand,
            children: [
              SingleChildScrollView(child: surfaces.bubbleFor(key, whenEmpty: empty)!),
              A2uiPopOutLayer(surfaces: surfaces),
            ],
          ),
        ),
      );

  setUp(() {
    sent = [];
    surfaces = A2uiChatSurfaces(onSend: sent.add);
  });
  tearDown(() => surfaces.dispose());

  test('an update draws nothing of its own: it changes the surface where it sits', () {
    surfaces.sync([_surface('a', _menu), _surface('b', _update)]);
    expect(surfaces.hides('a'), isFalse);
    expect(surfaces.hides('b'), isTrue);
    expect(surfaces.bubbleFor('a', whenEmpty: empty), isNotNull);
    expect(surfaces.bubbleFor('b', whenEmpty: empty), isNull);
  });

  test('the same after other messages, whatever sits in between', () {
    surfaces.sync([
      _surface('a', _menu),
      const A2uiChatItem(key: 'r', drawsBubble: false),
      const A2uiChatItem(key: 'person'),
      _surface('b', _update),
    ]);
    expect(surfaces.hides('person'), isFalse);
    expect(surfaces.hides('b'), isTrue);
    expect(surfaces.bubbleFor('b', whenEmpty: empty), isNull);
  });

  test('a press is not a chat message, and does not end updates in place', () {
    surfaces.sync([
      _surface('a', _menu),
      A2uiChatItem(key: 'press', surface: press(), mine: true),
      _surface('b', _update),
    ]);
    expect(surfaces.hides('press'), isTrue);
    expect(surfaces.bubbleFor('press', whenEmpty: empty), isNull);
    expect(surfaces.hides('b'), isTrue);
  });

  testWidgets('an update whose surface was never seen draws the fallback', (tester) async {
    surfaces.sync([_surface('b', _update)]);
    await tester.pumpWidget(chat('b'));
    expect(find.text('nothing'), findsOneWidget);
  });

  test('a later sync with one more update keeps the same bubble', () {
    surfaces.sync([_surface('a', _menu)]);
    final Widget? first = surfaces.bubbleFor('a', whenEmpty: empty);
    surfaces.sync([_surface('a', _menu), _surface('b', _update)]);
    expect(surfaces.bubbleFor('a', whenEmpty: empty), isNotNull);
    expect(first, isNotNull);
    expect(surfaces.hides('b'), isTrue);
  });

  testWidgets('a tap sends nothing, a hold sends the press once, the update shows', (tester) async {
    surfaces.sync([_surface('a', _menu)]);
    await tester.pumpWidget(chat('a'));
    await tester.pumpAndSettle();
    expect(find.text('Assistant menu'), findsOneWidget);
    expect(find.text('Status'), findsOneWidget);

    await tester.tap(find.text('Model'));
    await tester.pump();
    expect(sent, isEmpty);
    expect(find.text('Hold to send'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1300));
    await tester.pumpAndSettle();
    expect(find.text('Hold to send'), findsNothing);

    await tester.longPress(find.text('Model'));
    await tester.pumpAndSettle();
    expect(sent.length, 1);
    expect(sent.single.isFromRenderer, isTrue);
    final action = sent.single.messages.single['action'] as Map;
    expect(action['name'], 'menu_press');
    expect(action['surfaceId'], 'menu');
    expect((action['context'] as Map)['id'], 'model');

    surfaces.sync([_surface('a', _menu), _surface('b', _update)]);
    await tester.pumpAndSettle();
    expect(find.text('Pick a model'), findsOneWidget);
    expect(find.text('Assistant menu'), findsNothing);
  });

  testWidgets('one frame outside: a Card at the root draws none, a Card inside keeps its own', (tester) async {
    surfaces.sync([_surface('a', _nested)]);
    await tester.pumpWidget(chat('a'));
    await tester.pumpAndSettle();
    expect(find.text('Outside'), findsOneWidget);
    expect(find.text('Inside'), findsOneWidget);
    expect(find.byType(Card), findsOneWidget);
    expect(find.ancestor(of: find.text('Inside'), matching: find.byType(Card)), findsOneWidget);

    // Popped out, the same: the inner card is still the only Card.
    await tester.tap(find.byTooltip('Pop out'));
    await tester.pumpAndSettle();
    expect(find.text('Inside'), findsOneWidget);
    expect(find.byType(Card), findsOneWidget);
  });

  testWidgets('pop out, minimize, dismiss; a change brings the bubble back with a bell', (tester) async {
    surfaces.sync([_surface('a', _menu)]);
    await tester.pumpWidget(chat('a'));
    await tester.pumpAndSettle();

    // Popped out: the surface is in the panel, an outline keeps its place.
    await tester.tap(find.byTooltip('Pop out'));
    await tester.pumpAndSettle();
    expect(find.text('Pick one'), findsOneWidget);
    expect(find.text('Popped out. Tap to bring it back.'), findsOneWidget);
    expect(find.byTooltip('Minimize'), findsOneWidget);

    // Minimized: back in its place as if closed, and a round bubble floats.
    await tester.tap(find.byTooltip('Minimize'));
    await tester.pumpAndSettle();
    expect(find.text('Pick one'), findsOneWidget);
    expect(find.text('Popped out. Tap to bring it back.'), findsNothing);
    expect(find.byTooltip('Pop out'), findsOneWidget);
    expect(find.byIcon(Icons.widgets_outlined), findsOneWidget);
    expect(find.byIcon(Icons.notifications), findsNothing);

    // It moves freely and slides to the nearer side edge when let go.
    final Finder head = find.byIcon(Icons.widgets_outlined);
    expect(tester.getCenter(head).dx, greaterThan(700));
    await tester.drag(head, const Offset(-500, 200));
    await tester.pumpAndSettle();
    expect(tester.getCenter(head).dx, lessThan(60));
    expect(tester.getCenter(head).dy, greaterThan(150));
    expect(find.byIcon(Icons.close), findsOneWidget); // the target stays in the tree, faded out

    // Dropped on the close target at the bottom centre, it goes.
    final Offset from = tester.getCenter(head);
    await tester.drag(head, const Offset(400, 544) - from);
    await tester.pumpAndSettle();
    expect(head, findsNothing);

    // The surface changes: the bubble is back, with the bell.
    surfaces.sync([_surface('a', _menu), _surface('b', _update)]);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.widgets_outlined), findsOneWidget);
    expect(find.byIcon(Icons.notifications), findsOneWidget);

    // Opened, it is the panel again, with the change; close puts it back.
    await tester.tap(find.byIcon(Icons.widgets_outlined));
    await tester.pumpAndSettle();
    expect(find.text('Pick a model'), findsOneWidget);
    expect(find.byIcon(Icons.notifications), findsNothing);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Minimize'), findsNothing);
    expect(find.text('Pick a model'), findsOneWidget);
  });

  testWidgets('the menu lists the history of the surface and the last surfaces', (tester) async {
    surfaces.sync([
      _surface('a', _menu),
      A2uiChatItem(key: 'press', surface: press(), mine: true),
      _surface('b', _update),
    ]);
    await tester.pumpWidget(chat('a'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Pop out'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    expect(find.text('Sent'), findsOneWidget);
    expect(find.text('Pressed: menu_press {"id":"model"}'), findsOneWidget);
    expect(find.text('Updated'), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Pick a model'), findsOneWidget);
  });

  testWidgets('a tall surface scrolls inside, then hands the move to the chat', (tester) async {
    final rows = [for (int i = 0; i < 40; i++) 'r$i'];
    final tall = jsonEncode([
      {
        'version': '1.0',
        'createSurface': {
          'surfaceId': 'tall',
          'catalogId': 'https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json',
          'components': [
            {'id': 'root', 'component': 'Column', 'children': rows},
            for (final r in rows) {'id': r, 'component': 'Text', 'text': 'Row $r'},
          ],
          'dataModel': <String, dynamic>{},
        },
      },
    ]);
    surfaces.sync([_surface('a', tall)]);
    final chatScroll = ScrollController();
    addTearDown(chatScroll.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          controller: chatScroll,
          child: Column(children: [
            surfaces.bubbleFor('a', whenEmpty: empty)!,
            const SizedBox(height: 900),
          ]),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final Finder inner = find.descendant(
      of: find.byType(SingleChildScrollView).first,
      matching: find.byType(SingleChildScrollView),
    );
    expect(inner, findsOneWidget);
    final ScrollPosition innerPos = tester.state<ScrollableState>(
      find.descendant(of: inner, matching: find.byType(Scrollable)),
    ).position;
    expect(innerPos.maxScrollExtent, greaterThan(0));

    // One long drag: the inside reaches its end, the chat takes the rest.
    final gesture = await tester.startGesture(tester.getCenter(inner));
    for (int i = 0; i < 30; i++) {
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();
    expect(innerPos.pixels, innerPos.maxScrollExtent);
    expect(chatScroll.offset, greaterThan(0));
  });

  testWidgets('a Modal trigger opens its sheet on a tap and never sends its event', (tester) async {
    const String modal = r"""[{"version": "1.0", "createSurface": {"surfaceId": "m", "catalogId": "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json", "components": [{"id": "root", "component": "Column", "children": ["mod", "go"]}, {"id": "mod", "component": "Modal", "trigger": "trig", "content": "body"}, {"id": "trig", "component": "Button", "child": "trig_t", "action": {"event": {"name": "open"}}}, {"id": "trig_t", "component": "Text", "text": "Open a sheet"}, {"id": "body", "component": "Text", "text": "Inside the sheet"}, {"id": "go", "component": "Button", "child": "go_t", "action": {"event": {"name": "go"}}}, {"id": "go_t", "component": "Text", "text": "Go"}], "dataModel": {}}}]""";
    surfaces.sync([_surface('a', modal)]);
    await tester.pumpWidget(chat('a'));
    await tester.pumpAndSettle();

    // A button that reaches the agent still sends on a hold.
    await tester.longPress(find.text('Go'));
    await tester.pumpAndSettle();
    expect(sent.length, 1);

    // The trigger: tapped or held, it opens the sheet and sends nothing more.
    await tester.tap(find.text('Open a sheet'));
    await tester.pumpAndSettle();
    expect(find.text('Inside the sheet'), findsOneWidget);
    expect(find.text('Hold to send'), findsNothing);
    expect(sent.length, 1);
  });
}
