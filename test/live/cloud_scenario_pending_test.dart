import 'package:flutter_test/flutter_test.dart';
import 'package:notes/sync/cloud/cloud_api.dart';

import 'cloud_scenario.dart';

void main() {
  test('scenario keeps waiting while no library exists yet', () {
    expect(scenarioLibraryPending(CloudErrorKind.libraryMissing), isTrue);
    expect(scenarioLibraryPending(CloudErrorKind.libraryMismatch), isTrue);
    expect(scenarioLibraryPending(CloudErrorKind.notFound), isTrue);
    expect(scenarioLibraryPending(CloudErrorKind.unauthorized), isFalse);
  });
}
