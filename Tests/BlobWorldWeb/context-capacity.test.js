import {test} from 'node:test';
import assert from 'node:assert/strict';
import {toBlobWorld} from '../../visualizer/visualizer/BlobWorldWeb/state/Client.js';

test('Codex Blob World keeps estimates labelled and unavailable evidence absent', () => {
  const make = (source, fraction) => toBlobWorld({sessions: [{id: 'fixture', provider: 'codex', status: 'working', displayName: 'Fixture', contextCapacitySource: source, contextFraction: fraction}]}).projects[0].parent;
  const estimate = make('estimated', .5);
  assert.equal(estimate.contextCapacitySource, 'estimated');
  assert.match(estimate.label, /^Est\./);
  assert.equal(estimate.context, .5);
  const unknown = make('unavailable', undefined);
  assert.equal(unknown.contextEvidence, null);
  assert.equal(unknown.contextCapacitySource, 'unavailable');
  assert.doesNotMatch(unknown.label, /Est\./);
  assert.equal(make(undefined, .5).label, 'Fixture');
  assert.equal(make('observed', .5).label, 'Fixture');
});
