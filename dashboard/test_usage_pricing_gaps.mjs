// Real analytics contract: recorded usage without a price is not zero usage.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const html = fs.readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const block = html.match(/\/\* history-contract:start \*\/([\s\S]*?)\/\* history-contract:end \*\//)[1];
const h = vm.runInNewContext(`(() => {${block}; return {historyBuckets, historyStacks, historyWeekOnlyTotal, historyHourly, historyForMachine};})()`);
const metrics = ['tokens', 'apiPriceMicros', 'facts', 'pricingGap_requestTierMissing'];
const doc = {metrics, firstDay:'2026-10-19', lastDay:'2026-10-25', dimensions:{provider:{series:[
  {key:'openai',label:'OpenAI',slot:4}, {key:'anthropic',label:'Anthropic',slot:0}
]}}, days:[
  {day:'2026-10-19', total:[1000,0,2,2], provider:[[0,1000,0,2,2]]},
  {day:'2026-10-25', total:[2000,7_000_000,3,1], provider:[[0,1000,2_000_000,2,1],[1,1000,5_000_000,1,0]]}
],weeks:[],hours:{days:['2026-10-19'],entries:[],tools:[]}};
const buckets = h.historyBuckets(doc,'7d','day','2026-10-25').buckets;
const stacks = h.historyStacks(doc,buckets,'provider','total',new Set(['anthropic']));
assert.equal(stacks[0].unpricedCount,2,'an entirely unpriced day retains its recorded-usage signal');
assert.equal(stacks[0].segments.length,1,'unpriced OpenAI is not dropped as an absent series');
assert.equal(stacks[0].total,0,'unknown prices must not be invented');
assert.equal(stacks.at(-1).total,2,'known dollars remain unchanged');
assert.equal(stacks.at(-1).unpricedCount,1,'mixed priced/unpriced usage marks the subtotal incomplete');
assert.match(h.historyHourly(doc,'2026-10-19',buckets[0],'provider','total',new Set(['anthropic'])).detail.chartUnavailable,
  /usage recorded.*valuation unavailable/i,'a day with unpriced usage is not described as having no usage');
const anthropic = h.historyStacks(doc,buckets,'provider','total',new Set(['openai']));
assert.equal(anthropic.at(-1).unpricedCount || 0,0,'hiding OpenAI also hides its pricing gaps');
const tokens = h.historyStacks(doc,buckets,'provider','tokens',new Set(['anthropic']));
assert.equal(tokens[0].total,1000,'tokens remain visible on an unpriced day');
assert.equal(tokens[0].unpricedCount || 0,0,'pricing gaps do not relabel token totals');
// Execute the actual page renderer too; no copied summary/table templates.
const listeners = {};
const section = {clientWidth:390, innerHTML:'', addEventListener:(event,fn)=>{listeners[event]=fn;}, querySelector:()=>null};
class Clock extends Date { static now(){return Date.parse('2026-10-25T12:00:00Z');} }
const start = html.indexOf('/* history-contract:start */');
const end = html.indexOf('</script>',start);
vm.runInNewContext(html.slice(start,end), {
  document:{getElementById:id=>id==='usageHistory'?section:null,addEventListener:()=>{}},
  window:{addEventListener:()=>{}}, Date:Clock, Intl, AbortSignal,
  fetch:async()=>({ok:true,json:async()=>doc}), setInterval:()=>{},
  COST_ESTIMATE_HELP:'API equivalent, not a subscription bill'
});
await new Promise(setImmediate);
assert.match(section.innerHTML,/partial|priced portion/i,'the rendered headline cannot imply a complete dollar total');
assert.match(section.innerHTML,/3.*unpriced/i,'the selected range names its unpriced records');
assert.match(section.innerHTML,/2 of 7 days with usage/,'an entirely unpriced day is not called inactive');
assert.match(section.innerHTML,/Not priced/,'an unpriced table cell is not drawn as zero or a dot');
listeners.click({target:{closest:selector=>selector==='[data-history-series]'?{getAttribute:()=> 'openai'}:null}});
assert.doesNotMatch(section.innerHTML,/records unpriced|· partial/,'actual legend filtering recomputes the selected pricing coverage');
const weekDoc={...doc,days:[],weeks:[{week:'2026-W43',start:'2026-10-19',weekOnly:true,total:[1000,0,4,4],provider:[[0,1000,0,4,4]]}]};
assert.equal(h.historyWeekOnlyTotal(weekDoc,'7d','2026-10-25','provider','total',new Set()).unpricedCount,4,
  'week-only unpriced facts survive the day-view range summary without fake dollars');
// A valued nominal estimate is NOT an excluded gap. Execute the real renderer
// with the appended, name-addressed provenance field (old vectors stay valid).
const estimateDoc = {...doc, metrics:[...metrics,'pricingEstimate_contextTierUnknown'], days:[
  {day:'2026-10-25',total:[3000,9_000_000,3,0,2],provider:[[0,2000,4_000_000,2,0,2],[1,1000,5_000_000,1,0,0]]}
]};
const estimateBuckets = h.historyBuckets(estimateDoc,'7d','day','2026-10-25').buckets;
const estimateStacks = h.historyStacks(estimateDoc,estimateBuckets,'provider','total',new Set());
assert.equal(estimateStacks.at(-1).total,9,'restored nominal amount is in the normal total');
assert.equal(estimateStacks.at(-1).tierEstimatedCount,2,'valued aggregate carries context-tier uncertainty');
assert.equal(estimateStacks.at(-1).unpricedCount || 0,0,'valued estimates are not excluded gaps');
assert.equal(h.historyStacks(estimateDoc,estimateBuckets,'provider','total',new Set(['openai'])).at(-1).tierEstimatedCount || 0,0,
  'hidden providers also hide their estimate provenance');
assert.equal(h.historyStacks(estimateDoc,estimateBuckets,'provider','tokens',new Set()).at(-1).tierEstimatedCount || 0,0,
  'tier uncertainty describes dollars, not token completeness');
vm.runInNewContext(html.slice(start,end), {
  document:{getElementById:id=>id==='usageHistory'?section:null,addEventListener:()=>{}},
  window:{addEventListener:()=>{}}, Date:Clock, Intl, AbortSignal,
  fetch:async()=>({ok:true,json:async()=>estimateDoc}), setInterval:()=>{},
  COST_ESTIMATE_HELP:'API equivalent, not a subscription bill'
});
await new Promise(setImmediate);
assert.match(section.innerHTML,/\$9\.00/,'normal rendered total includes the estimated aggregate');
assert.match(section.innerHTML,/2(?: |&nbsp;)records estimated.*context tier unknown/i,'uncertainty is visible, not only a tooltip');
assert.doesNotMatch(section.innerHTML,/records unpriced|· partial/,'estimate-only coverage is not called partial');
assert.match(section.innerHTML,/1 of 7 days with usage/,'valued estimates retain active-day semantics');
const estimatedWeek = {...estimateDoc,days:[],weeks:[{week:'2026-W43',start:'2026-10-19',weekOnly:true,
  total:[2000,4_000_000,2,0,2],provider:[[0,2000,4_000_000,2,0,2]]}]};
assert.equal(h.historyWeekOnlyTotal(estimatedWeek,'7d','2026-10-25','provider','total',new Set()).tierEstimatedCount,2,
  'week-only provenance reaches the normal range headline');
const hourly = h.historyHourly(estimateDoc,'2026-10-25',estimateBuckets.at(-1),'provider','total',new Set());
assert.equal(hourly.detail.unplaced.tierEstimatedCount,2,'day-only correction stays visible in the hourly remainder');
assert.equal(hourly.detail.unplaced.total,9,'missing hourly per-fact evidence never erases the corrected day total');
const machineDoc = {...estimateDoc,dimensions:{...estimateDoc.dimensions,machine:{series:[{key:'local',label:'This Mac'},{key:'peer',label:'Other Mac'}]}},
  machines:{local:{days:estimateDoc.days,weeks:[]},peer:{days:[],weeks:[]}}};
const peer = h.historyForMachine(machineDoc,{origin:'peer',name:'Other Mac'});
assert.equal(h.historyStacks(peer,h.historyBuckets(peer,'7d','day','2026-10-25').buckets,'provider','total',new Set())
  .reduce((sum,s)=>sum+(s.tierEstimatedCount||0),0),0,'machine filtering cannot inherit another machine’s estimate provenance');
const mixedDoc={...estimateDoc,days:[{day:'2026-10-25',total:[3000,9_000_000,4,1,2],
  provider:[[0,2000,4_000_000,3,1,2],[1,1000,5_000_000,1,0,0]]}]};
const mixed=h.historyStacks(mixedDoc,h.historyBuckets(mixedDoc,'7d','day','2026-10-25').buckets,'provider','total',new Set()).at(-1);
assert.equal(mixed.tierEstimatedCount,2,'mixed coverage still names valued estimates');
assert.equal(mixed.unpricedCount,1,'only genuinely excluded records count as unpriced');
assert.equal(mixed.total,9,'estimate and known money combine without a cache/multiplier double count');
const localDoc = {...doc, metrics:[...metrics,'pricingEstimate_userPrice','selfHostedNoPriceTokens'], days:[
 {day:'2026-10-25',total:[1500000,2850000,2,1,1,500000],provider:[[0,1500000,2850000,2,1,1,500000]]}
]};
const localStacks = h.historyStacks(localDoc,h.historyBuckets(localDoc,'7d','day','2026-10-25').buckets,'provider','total',new Set());
assert.equal(localStacks.at(-1).userPricedCount,1,'your price provenance is not a published catalogue rate');
assert.equal(localStacks.at(-1).noPriceTokens,500000,'unpriced local usage carries tokens');
vm.runInNewContext(html.slice(start,end), {
 document:{getElementById:id=>id==='usageHistory'?section:null,addEventListener:()=>{}},
 window:{addEventListener:()=>{}}, Date:Clock, Intl, AbortSignal,
 fetch:async()=>({ok:true,json:async()=>localDoc}),setInterval:()=>{}, COST_ESTIMATE_HELP:'API equivalent / not a bill'
});
await new Promise(setImmediate);
assert.match(section.innerHTML,/your price.*not a bill/i,'user rates visibly distinct from published price');
assert.match(section.innerHTML,/no price · 500,000 tokens/i,'no-price local usage is tokens-only, not unavailable');
assert.equal(h.historyStacks(localDoc,h.historyBuckets(localDoc,'7d','day','2026-10-25').buckets,'provider','tokens',new Set()).at(-1).userPricedCount||0,0,'token view uses normal model presentation');
console.log('usage pricing-gap contract and actual page renderer passed');
