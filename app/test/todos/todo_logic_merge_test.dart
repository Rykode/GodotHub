import 'package:flutter_test/flutter_test.dart';
import 'package:godothub/src/rust/api/types.dart';
import 'package:godothub/todos/todo_logic.dart';

ProjectTodo _todo({String title = 'A', TodoStatus status = TodoStatus.todo, List<TodoChecklistItem> checklist = const []}) =>
    ProjectTodo(id: '1', title: title, status: status, area: TodoArea.other, createdAt: '2026-01-01T00:00:00Z', checklist: checklist);

void main() {
  test('an edit keeps fields changed elsewhere since the modal opened', () {
    final original = _todo();
    final live = _todo(
      status: TodoStatus.done,
      checklist: const [TodoChecklistItem(id: 'c', text: 'x', done: true)],
    );
    final merged = mergeEditedTodo(
      original: original,
      edited: _todo(title: 'B'),
      live: live,
    );
    expect(merged.title, 'B');
    expect(merged.status, TodoStatus.done);
    expect(merged.checklist.single.done, isTrue);
  });

  test('a field the user edited wins over the live value', () {
    final merged = mergeEditedTodo(
      original: _todo(),
      edited: _todo(status: TodoStatus.paused),
      live: _todo(status: TodoStatus.done),
    );
    expect(merged.status, TodoStatus.paused);
  });
}
