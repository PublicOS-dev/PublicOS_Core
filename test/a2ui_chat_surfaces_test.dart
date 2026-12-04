import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/publicos_core.dart';

// What gpette's showSurface sends for a small menu, and an update of its title.
const String _menu = r"""[{"version": "1.0", "createSurface": {"surfaceId": "menu", "catalogId": "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json", "components": [{"id": "btn", "component": "Button", "child": "btn_child", "action": {"event": {"name": "menu_press", "context": {"id": {"@path": "id"}}}}}, {"id": "btn_child", "component": "Text", "text": {"@path": "label"}}, {"id": "root", "component": "Card", "child": "root_child"}, {"id": "root_child", "component": "Column", "children": ["root_child_children_0", "root_child_children_1", "root_child_children_2"]}, {"id": "root_child_children_0", "component": "Text", "text": "Pick one"}, {"id": "root_child_children_1", "component": "Text", "text": {"@path": "/title"}}, {"id": "root_child_children_2", "component": "Column", "children": {"path": "/items", "componentId": "btn"}}], "dataModel": {"title": "Assistant menu", "items": [{"id": "status", "label": "Status"}, {"id": "model", "label": "Model"}]}}}]""";
const String _update = r"""[{"version": "1.0", "updateDataModel": {"surfaceId": "menu", "path": "/title", "value": "Pick a model"}}]""";

A2uiContent _content(String messages) =>
    A2uiContent.fromJson({'messages': jsonDecode(messages)});

A2uiChatItem _surface(String key, String messages) =>
    A2uiChatItem(key: key, surface: _content(messages));

void main() {
  late A2uiChatSurfaces surfaces;
  late List<A2uiContent> sent;
  Widget empty() => const Text('nothing');

  setUp(() {
    sent = [];
    surfaces = A2uiChatSurfaces(onSend: sent.add);
  });
  tearDown(() => surfaces.dispose());

  test('an update lands in place while its surface is the last bubble', () {
    surfaces.sync([_surface('a', _menu), _surface('b', _update)]);
    expect(surfaces.updatedInPlace('a'), isFalse);
    expect(surfaces.updatedInPlace('b'), isTrue);
    expect(surfaces.bubbleFor('a', whenEmpty: empty), isNotNull);
    expect(surfaces.bubbleFor('b', whenEmpty: empty), isNull);
  });

  test('a reaction in between does not count as a bubble', () {
    surfaces.sync([
      _surface('a', _menu),
      const A2uiChatItem(key: 'r', drawsBubble: false),
      _surface('b', _update),
    ]);
    expect(surfaces.updatedInPlace('b'), isTrue);
  });

  test('after another message, an update is drawn as a new surface', () {
    surfaces.sync([
      _surface('a', _menu),
      const A2uiChatItem(key: 'person'),
      _surface('b', _update),
    ]);
    expect(surfaces.updatedInPlace('b'), isFalse);
    expect(surfaces.bubbleFor('a', whenEmpty: empty), isA<IgnorePointer>());
    final Widget? fresh = surfaces.bubbleFor('b', whenEmpty: empty);
    expect(fresh, isNotNull);
    expect(fresh, isNot(isA<IgnorePointer>()));
    expect(fresh, isNot(isA<Text>()));
  });

  test('the press a person sent back also counts as a bubble', () {
    final press = A2uiContent.fromJson({
      'messages': [
        {'version': '1.0', 'action': {'name': 'menu_press', 'surfaceId': 'menu', 'context': {'id': 'model'}}},
      ],
    });
    surfaces.sync([
      _surface('a', _menu),
      A2uiChatItem(key: 'press', surface: press),
      _surface('b', _update),
    ]);
    expect(surfaces.updatedInPlace('b'), isFalse);
  });

  test('an update whose surface was never seen draws the fallback', () {
    surfaces.sync([_surface('b', _update)]);
    expect(surfaces.bubbleFor('b', whenEmpty: empty), isA<Text>());
  });

  test('a later sync with one more update keeps the same bubble', () {
    surfaces.sync([_surface('a', _menu)]);
    final Widget? first = surfaces.bubbleFor('a', whenEmpty: empty);
    surfaces.sync([_surface('a', _menu), _surface('b', _update)]);
    expect(surfaces.bubbleFor('a', whenEmpty: empty), isNotNull);
    expect(first, isNotNull);
    expect(surfaces.updatedInPlace('b'), isTrue);
  });

  testWidgets('the surface draws, the update shows, a press goes out once', (tester) async {
    surfaces.sync([_surface('a', _menu)]);
    Widget app() => MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: surfaces.bubbleFor('a', whenEmpty: empty)!)),
        );
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('Assistant menu'), findsOneWidget);
    expect(find.text('Status'), findsOneWidget);
    expect(sent, isEmpty);

    await tester.tap(find.text('Model'));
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
}
