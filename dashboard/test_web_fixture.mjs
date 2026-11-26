// Synthetic only: no installed state, accounts, transcript text or private paths.
export function dashboardFixture({sameAccount = false, legacy = false} = {}) {
  const accountKey = legacy ? 'weeklyAccountFingerprint' : 'weeklyAccountCorrelator';
  const machine = (name, index) => ({
    name, origin: index ? 'peer' : 'local', status: 'live',
    state: {
      schemaVersion: legacy ? 1 : 2, machineName: name, generatedAt: new Date().toISOString(),
      rateLimits: {claude: {
        [accountKey]: index && !sameAccount ? 'fixture-account-b' : 'fixture-account-a',
        weekly: {usagePercent: index ? 42 : 18, isStale: false,
          observedAt: index ? '2026-10-02T12:01:00Z' : '2026-10-02T12:00:00Z', resetsAt: '2999-10-05T00:00:00Z'},
      }},
      weekly: {claude: {weekId: '2026-W40', weekStart: '2026-09-28T00:00:00Z', tokens: 1200000, costUSD: 12, activeSeconds: 3600}},
      sessions: [{id: 'fixture-session', provider: 'claude', displayName: index ? 'Review' : 'Build dashboard',
        model: 'claude-opus-4-6', status: 'working', isAlive: true,
        contextUsed: 390000, contextLimit: 1000000, contextFraction: .39,
        tokens: {total: 800000}, costs: {totalUSD: 3.25}, activeSeconds: 120, toolCallCount: 8,
        activeTools: ['Read', 'Edit'], children: []}],
    },
  });
  return {machines: [machine('Fixture Desk machine', 0), machine('Fixture Travel machine', 1)],
    local: {status: 'live'}, peer: {enabled: true, status: 'live'}};
}

export const usageFixture = {
  schemaVersion: 1, generator: 'visualizer.usage-report.summary', accountingZone: 'UTC',
  periods: [{
    period: {grain: 'day', key: '2026-10-02', status: 'live', startDayKey: '2026-10-02', lastDayKey: '2026-10-02', dayCount: 1},
    filters: {billingScope: 'both', measurementSources: ['claude'], measurementAuthority: 'fixture'},
    totals: {totalTokens: 2400000, money: [{kind: 'subscriptionAPIEquivalent', usd: 24}], quality: []},
    sections: [], coverage: {completenessLabel: 'Live period'},
  }],
};
// Independently capped dimensions, not a nested tree. Long synthetic labels
// and all source/quality variants exercise phone layouts without private data.
export function drilldownFixture() {
  const fixture = structuredClone(usageFixture);
  const sources = ['hermes.session_model_usage.v1', 'claude-code.transcript_usage.v1', 'codex-cli.rollout_usage.v1'];
  const qualities = ['estimated', 'exactSourceRecorded', 'reconstructed'];
  const row = (key, totalTokens, index = 0) => ({key, label: key || 'Unattributed (source reported no value)',
    totals: {totalTokens, quality: [{quality: qualities[index], factCount: 1}]}, measurementSources: sources});
  const period = fixture.periods[0];
  period.totals.totalTokens = 1560200000;
  period.sections = [
    {dimension: 'profile', dimensionLabel: 'Profile', truncated: true,
      rows: [row('fixture-profile-with-a-deliberately-long-name', 577400000)]},
    {dimension: 'parent_session', dimensionLabel: 'Parent session', truncated: true,
      rows: [row(null, 292800000, 2), row('session-fixture-parent-with-a-deliberately-long-identifier', 293700000, 1)]},
    {dimension: 'child_session', dimensionLabel: 'Delegated child', truncated: true,
      rows: [row(null, 292800000, 2), row('session-fixture-delegated-child-with-a-deliberately-long-identifier', 8600000, 1)]},
    {dimension: 'provider', dimensionLabel: 'Provider', truncated: false,
      rows: [row('fixture-provider', 1560200000)]},
    {dimension: 'model', dimensionLabel: 'Model', truncated: false,
      rows: [row('fixture-model-with-a-deliberately-long-name', 1560200000, 2)]},
    {dimension: 'harness', dimensionLabel: 'Harness', truncated: false,
      rows: [row('fixture-harness-with-a-deliberately-long-name', 1560200000, 1)]},
    {dimension: 'machine', dimensionLabel: 'Machine', truncated: false,
      rows: [row('fixture-machine-with-a-deliberately-long-name', 1560200000, 2)]},
  ];
  return fixture;
}

;

// Three Macs with long synthetic names: the phone tab row must keep every one
// readable (the third used to be clipped to its first letter at 390 px).
export function threeMachineFixture() {
  const fixture = dashboardFixture();
  const third = structuredClone(fixture.machines[1]);
  third.name = 'Fixture Studio Workstation';
  third.state.machineName = third.name;
  third.state.sessions = [{...third.state.sessions[0], id: 'fixture-codex', provider: 'codex',
    displayName: 'Refactor importer', model: 'gpt-5-codex', contextUsed: 120000, contextLimit: 400000, contextFraction: .3}];
  const resetsAt = new Date(Date.now() + (3 * 24 + 5) * 3600 * 1000).toISOString();
  for (const machine of [...fixture.machines, third]) machine.state.rateLimits['claude'].weekly.resetsAt = resetsAt;
  fixture.machines[0].name = 'Fixture Desk machine Office';
  fixture.machines[1].name = 'Fixture Travel machine Pro';
  fixture.machines.push(third);
  return fixture;
}

// A usage period shaped like the app's published document, with the per-class
// rows the billing-scope block reads and the five labelled money kinds.
export function billingUsageFixture() {
  const totals = (totalTokens, quality = 'exactSourceRecorded') => ({totalTokens, factCount: 3,
    quality: [{quality, label: 'Exact', factCount: 3}]});
  const money = (kind, label, usd, isCharge = false) => ({kind, label, usd, microUSD: 0, isCharge, isEquivalent: !isCharge});
  const fixture = structuredClone(usageFixture);
  const period = fixture.periods[0];
  period.totals = {...totals(2400000), money: [
    money('actualAPI', 'Actual API spend', '1.250000', true),
    money('estimatedAPI', 'Estimated API spend', '0.333785'),
    money('subscriptionAPIEquivalent', 'Subscription API-price equivalent', '4275.847842'),
    money('sourceReportedUnknown', 'Source-reported amount (billing semantics unknown)', '0.000000'),
    money('combinedAPIEquivalent', 'Combined API equivalent', '4277.431627'),
  ]};
  period.unknownBucket = totals(140000);
  period.coverage = {completenessLabel: 'Complete', labels: ['Exact', 'Estimated'], warnings: [],
    sourceVersions: {usage_ledger_schema: '4'}};
  period.sections = [
    {dimension: 'provider', dimensionLabel: 'Provider', truncated: false, rows: [
      {key: 'anthropic', label: 'anthropic', totals: totals(1800000), measurementSources: ['claude-code.transcript_usage.v1']},
      {key: 'openai', label: 'openai', totals: totals(600000), measurementSources: ['hermes.session_model_usage.v1']}]},
    {dimension: 'billing_class', dimensionLabel: 'Billing class', truncated: false, rows: [
      {key: 'meteredAPI', label: 'meteredAPI', totals: totals(100000), measurementSources: ['hermes.session_model_usage.v1']},
      {key: 'localSelfHosted', label: 'localSelfHosted', totals: totals(0), measurementSources: []},
      {key: 'subscriptionIncluded', label: 'subscriptionIncluded', totals: totals(2300000), measurementSources: ['claude-code.transcript_usage.v1']}]},
  ];
  return fixture;
}

// A synthetic usage history in the producer's shape: `days` days ending today
// (UTC accounting zone), each with a metric vector per active series.
export function historyFixture(days = 210) {
  const metrics = ['tokens', 'input', 'cacheRead', 'cacheWrite', 'output', 'calls', 'estimatedAPIMicros',
    'subscriptionEquivalentMicros', 'actualAPIMicros', 'reportedUnknownMicros', 'facts', 'apiPriceMicros',
    'payPerUseMicros', 'payPerUseEstimatedMicros'];
  const series = {
    provider: ['anthropic', 'openai', 'deepseek', 'other'], tool: ['claudeCode', 'codexCLI', 'hermes'],
    billing: ['subscriptionIncluded', 'meteredAPI'], machine: ['machine-fixture-a', 'machine-fixture-b'],
    model: ['fixture-model-large', 'fixture-model-small'],
  };
  const labels = {anthropic: 'Anthropic', openai: 'OpenAI', deepseek: 'DeepSeek', other: 'Other', claudeCode: 'Claude Code',
    codexCLI: 'Codex CLI', hermes: 'Hermes', subscriptionIncluded: 'Subscription included', meteredAPI: 'Pay-per-use API',
    'machine-fixture-a': 'Fixture Desk machine', 'machine-fixture-b': 'Fixture Travel machine', 'fixture-model-large': 'Fixture Large',
    'fixture-model-small': 'Fixture Small'};
  const vector = seed => {
    const tokens = 20000000 + ((seed * 7919) % 50) * 1500000;
    const price = 80000000 + ((seed * 104729) % 40) * 9000000;
    return [tokens, tokens / 10, tokens * .8, tokens / 20, tokens / 20, 400 + seed % 90, price / 8, price * .8, 0, 0, 30,
      price, price / 8, price / 8].map(Math.round);
  };
  const end = new Date();
  const key = offset => new Date(Date.UTC(end.getUTCFullYear(), end.getUTCMonth(), end.getUTCDate() - offset)).toISOString().slice(0, 10);
  const dayRows = [];
  for (let offset = days - 1; offset >= 0; offset -= 1) {
    const seed = days - offset;
    const row = {day: key(offset), total: vector(seed)};
    for (const [dimension, keys] of Object.entries(series)) {
      row[dimension] = keys.map((_, slot) => [slot, ...vector(seed + slot).map(value => Math.round(value / keys.length))]);
    }
    dayRows.push(row);
  }
  const dimensions = Object.fromEntries(Object.entries(series).map(([dimension, keys]) => [dimension,
    {label: dimension, series: keys.map((name, slot) => ({key: name, label: labels[name], slot: name === 'other' ? -1 : slot}))}]));
  return {schemaVersion: 1, generator: 'visualizer.usage-history', accountingZone: 'UTC', generatedAt: new Date().toISOString(),
    firstDay: key(days - 1), lastDay: key(0), metrics, days: dayRows, dimensions, weeks: [],
    coverage: {state: 'complete', reasons: []}};
}
