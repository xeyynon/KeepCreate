#!/usr/bin/env node
// kcrt-decrypt: recover Keepcrate files WITHOUT the app.
// Follows FORMAT.md. Written by the same author as the app (not an independent
// reading); uses only Node's built-in crypto (Node 16+).
//
// Usage:
//   node kcrt-decrypt.mjs --out <folder> <file-or-folder> [more...]
// Then type or paste your 24 recovery words and press Enter (they are read
// from standard input so they don't end up in your shell history).
//
// Input: the documents from your Keepcrate chat, e.g. the "files" folder of a
// Telegram Desktop "Export chat history". Every KCRT part is found by its
// header; parts are grouped per file, checked for completeness, decrypted and
// written to --out under their original names and folders.
import { createDecipheriv, createHash, hkdfSync } from 'node:crypto';
import { openSync, readSync, closeSync, readFileSync, readdirSync, statSync, mkdirSync, existsSync, appendFileSync, writeFileSync, unlinkSync } from 'node:fs';
import { join, resolve, sep } from 'node:path';

const WORDS = `
  abandon ability able about above absent absorb abstract absurd abuse access accident account accuse achieve acid
  acoustic acquire across act action actor actress actual adapt add addict address adjust admit adult advance
  advice aerobic affair afford afraid again age agent agree ahead aim air airport aisle alarm album
  alcohol alert alien all alley allow almost alone alpha already also alter always amateur amazing among
  amount amused analyst anchor ancient anger angle angry animal ankle announce annual another answer antenna antique
  anxiety any apart apology appear apple approve april arch arctic area arena argue arm armed armor
  army around arrange arrest arrive arrow art artefact artist artwork ask aspect assault asset assist assume
  asthma athlete atom attack attend attitude attract auction audit august aunt author auto autumn average avocado
  avoid awake aware away awesome awful awkward axis baby bachelor bacon badge bag balance balcony ball
  bamboo banana banner bar barely bargain barrel base basic basket battle beach bean beauty because become
  beef before begin behave behind believe below belt bench benefit best betray better between beyond bicycle
  bid bike bind biology bird birth bitter black blade blame blanket blast bleak bless blind blood
  blossom blouse blue blur blush board boat body boil bomb bone bonus book boost border boring
  borrow boss bottom bounce box boy bracket brain brand brass brave bread breeze brick bridge brief
  bright bring brisk broccoli broken bronze broom brother brown brush bubble buddy budget buffalo build bulb
  bulk bullet bundle bunker burden burger burst bus business busy butter buyer buzz cabbage cabin cable
  cactus cage cake call calm camera camp can canal cancel candy cannon canoe canvas canyon capable
  capital captain car carbon card cargo carpet carry cart case cash casino castle casual cat catalog
  catch category cattle caught cause caution cave ceiling celery cement census century cereal certain chair chalk
  champion change chaos chapter charge chase chat cheap check cheese chef cherry chest chicken chief child
  chimney choice choose chronic chuckle chunk churn cigar cinnamon circle citizen city civil claim clap clarify
  claw clay clean clerk clever click client cliff climb clinic clip clock clog close cloth cloud
  clown club clump cluster clutch coach coast coconut code coffee coil coin collect color column combine
  come comfort comic common company concert conduct confirm congress connect consider control convince cook cool copper
  copy coral core corn correct cost cotton couch country couple course cousin cover coyote crack cradle
  craft cram crane crash crater crawl crazy cream credit creek crew cricket crime crisp critic crop
  cross crouch crowd crucial cruel cruise crumble crunch crush cry crystal cube culture cup cupboard curious
  current curtain curve cushion custom cute cycle dad damage damp dance danger daring dash daughter dawn
  day deal debate debris decade december decide decline decorate decrease deer defense define defy degree delay
  deliver demand demise denial dentist deny depart depend deposit depth deputy derive describe desert design desk
  despair destroy detail detect develop device devote diagram dial diamond diary dice diesel diet differ digital
  dignity dilemma dinner dinosaur direct dirt disagree discover disease dish dismiss disorder display distance divert divide
  divorce dizzy doctor document dog doll dolphin domain donate donkey donor door dose double dove draft
  dragon drama drastic draw dream dress drift drill drink drip drive drop drum dry duck dumb
  dune during dust dutch duty dwarf dynamic eager eagle early earn earth easily east easy echo
  ecology economy edge edit educate effort egg eight either elbow elder electric elegant element elephant elevator
  elite else embark embody embrace emerge emotion employ empower empty enable enact end endless endorse enemy
  energy enforce engage engine enhance enjoy enlist enough enrich enroll ensure enter entire entry envelope episode
  equal equip era erase erode erosion error erupt escape essay essence estate eternal ethics evidence evil
  evoke evolve exact example excess exchange excite exclude excuse execute exercise exhaust exhibit exile exist exit
  exotic expand expect expire explain expose express extend extra eye eyebrow fabric face faculty fade faint
  faith fall false fame family famous fan fancy fantasy farm fashion fat fatal father fatigue fault
  favorite feature february federal fee feed feel female fence festival fetch fever few fiber fiction field
  figure file film filter final find fine finger finish fire firm first fiscal fish fit fitness
  fix flag flame flash flat flavor flee flight flip float flock floor flower fluid flush fly
  foam focus fog foil fold follow food foot force forest forget fork fortune forum forward fossil
  foster found fox fragile frame frequent fresh friend fringe frog front frost frown frozen fruit fuel
  fun funny furnace fury future gadget gain galaxy gallery game gap garage garbage garden garlic garment
  gas gasp gate gather gauge gaze general genius genre gentle genuine gesture ghost giant gift giggle
  ginger giraffe girl give glad glance glare glass glide glimpse globe gloom glory glove glow glue
  goat goddess gold good goose gorilla gospel gossip govern gown grab grace grain grant grape grass
  gravity great green grid grief grit grocery group grow grunt guard guess guide guilt guitar gun
  gym habit hair half hammer hamster hand happy harbor hard harsh harvest hat have hawk hazard
  head health heart heavy hedgehog height hello helmet help hen hero hidden high hill hint hip
  hire history hobby hockey hold hole holiday hollow home honey hood hope horn horror horse hospital
  host hotel hour hover hub huge human humble humor hundred hungry hunt hurdle hurry hurt husband
  hybrid ice icon idea identify idle ignore ill illegal illness image imitate immense immune impact impose
  improve impulse inch include income increase index indicate indoor industry infant inflict inform inhale inherit initial
  inject injury inmate inner innocent input inquiry insane insect inside inspire install intact interest into invest
  invite involve iron island isolate issue item ivory jacket jaguar jar jazz jealous jeans jelly jewel
  job join joke journey joy judge juice jump jungle junior junk just kangaroo keen keep ketchup
  key kick kid kidney kind kingdom kiss kit kitchen kite kitten kiwi knee knife knock know
  lab label labor ladder lady lake lamp language laptop large later latin laugh laundry lava law
  lawn lawsuit layer lazy leader leaf learn leave lecture left leg legal legend leisure lemon lend
  length lens leopard lesson letter level liar liberty library license life lift light like limb limit
  link lion liquid list little live lizard load loan lobster local lock logic lonely long loop
  lottery loud lounge love loyal lucky luggage lumber lunar lunch luxury lyrics machine mad magic magnet
  maid mail main major make mammal man manage mandate mango mansion manual maple marble march margin
  marine market marriage mask mass master match material math matrix matter maximum maze meadow mean measure
  meat mechanic medal media melody melt member memory mention menu mercy merge merit merry mesh message
  metal method middle midnight milk million mimic mind minimum minor minute miracle mirror misery miss mistake
  mix mixed mixture mobile model modify mom moment monitor monkey monster month moon moral more morning
  mosquito mother motion motor mountain mouse move movie much muffin mule multiply muscle museum mushroom music
  must mutual myself mystery myth naive name napkin narrow nasty nation nature near neck need negative
  neglect neither nephew nerve nest net network neutral never news next nice night noble noise nominee
  noodle normal north nose notable note nothing notice novel now nuclear number nurse nut oak obey
  object oblige obscure observe obtain obvious occur ocean october odor off offer office often oil okay
  old olive olympic omit once one onion online only open opera opinion oppose option orange orbit
  orchard order ordinary organ orient original orphan ostrich other outdoor outer output outside oval oven over
  own owner oxygen oyster ozone pact paddle page pair palace palm panda panel panic panther paper
  parade parent park parrot party pass patch path patient patrol pattern pause pave payment peace peanut
  pear peasant pelican pen penalty pencil people pepper perfect permit person pet phone photo phrase physical
  piano picnic picture piece pig pigeon pill pilot pink pioneer pipe pistol pitch pizza place planet
  plastic plate play please pledge pluck plug plunge poem poet point polar pole police pond pony
  pool popular portion position possible post potato pottery poverty powder power practice praise predict prefer prepare
  present pretty prevent price pride primary print priority prison private prize problem process produce profit program
  project promote proof property prosper protect proud provide public pudding pull pulp pulse pumpkin punch pupil
  puppy purchase purity purpose purse push put puzzle pyramid quality quantum quarter question quick quit quiz
  quote rabbit raccoon race rack radar radio rail rain raise rally ramp ranch random range rapid
  rare rate rather raven raw razor ready real reason rebel rebuild recall receive recipe record recycle
  reduce reflect reform refuse region regret regular reject relax release relief rely remain remember remind remove
  render renew rent reopen repair repeat replace report require rescue resemble resist resource response result retire
  retreat return reunion reveal review reward rhythm rib ribbon rice rich ride ridge rifle right rigid
  ring riot ripple risk ritual rival river road roast robot robust rocket romance roof rookie room
  rose rotate rough round route royal rubber rude rug rule run runway rural sad saddle sadness
  safe sail salad salmon salon salt salute same sample sand satisfy satoshi sauce sausage save say
  scale scan scare scatter scene scheme school science scissors scorpion scout scrap screen script scrub sea
  search season seat second secret section security seed seek segment select sell seminar senior sense sentence
  series service session settle setup seven shadow shaft shallow share shed shell sheriff shield shift shine
  ship shiver shock shoe shoot shop short shoulder shove shrimp shrug shuffle shy sibling sick side
  siege sight sign silent silk silly silver similar simple since sing siren sister situate six size
  skate sketch ski skill skin skirt skull slab slam sleep slender slice slide slight slim slogan
  slot slow slush small smart smile smoke smooth snack snake snap sniff snow soap soccer social
  sock soda soft solar soldier solid solution solve someone song soon sorry sort soul sound soup
  source south space spare spatial spawn speak special speed spell spend sphere spice spider spike spin
  spirit split spoil sponsor spoon sport spot spray spread spring spy square squeeze squirrel stable stadium
  staff stage stairs stamp stand start state stay steak steel stem step stereo stick still sting
  stock stomach stone stool story stove strategy street strike strong struggle student stuff stumble style subject
  submit subway success such sudden suffer sugar suggest suit summer sun sunny sunset super supply supreme
  sure surface surge surprise surround survey suspect sustain swallow swamp swap swarm swear sweet swift swim
  swing switch sword symbol symptom syrup system table tackle tag tail talent talk tank tape target
  task taste tattoo taxi teach team tell ten tenant tennis tent term test text thank that
  theme then theory there they thing this thought three thrive throw thumb thunder ticket tide tiger
  tilt timber time tiny tip tired tissue title toast tobacco today toddler toe together toilet token
  tomato tomorrow tone tongue tonight tool tooth top topic topple torch tornado tortoise toss total tourist
  toward tower town toy track trade traffic tragic train transfer trap trash travel tray treat tree
  trend trial tribe trick trigger trim trip trophy trouble truck true truly trumpet trust truth try
  tube tuition tumble tuna tunnel turkey turn turtle twelve twenty twice twin twist two type typical
  ugly umbrella unable unaware uncle uncover under undo unfair unfold unhappy uniform unique unit universe unknown
  unlock until unusual unveil update upgrade uphold upon upper upset urban urge usage use used useful
  useless usual utility vacant vacuum vague valid valley valve van vanish vapor various vast vault vehicle
  velvet vendor venture venue verb verify version very vessel veteran viable vibrant vicious victory video view
  village vintage violin virtual virus visa visit visual vital vivid vocal voice void volcano volume vote
  voyage wage wagon wait walk wall walnut want warfare warm warrior wash wasp waste water wave
  way wealth weapon wear weasel weather web wedding weekend weird welcome west wet whale what wheat
  wheel when where whip whisper wide width wife wild will win window wine wing wink winner
  winter wire wisdom wise wish witness wolf woman wonder wood wool word work world worry worth
  wrap wreck wrestle wrist write wrong yard year yellow you young youth zebra zero zone zoo
`.trim().split(/\s+/);
if (WORDS.length !== 2048) throw new Error('word list damaged');

const HEADER = 76, TAG = 16, SEG = 1024 * 1024;

function masterKeyFromWords(text) {
  // Accepts the app's "Copy words" text ("1. word" per line) as well as plain words.
  const list = text.toLowerCase().trim().split(/\s+/).filter((t) => t && !/^\d+[.):]?$/.test(t));
  if (list.length !== 24) throw new Error(`Expected 24 words, got ${list.length}.`);
  let bits = '';
  list.forEach((w, i) => {
    const idx = WORDS.indexOf(w);
    if (idx < 0) throw new Error(`Word ${i + 1} ("${w}") is not in the word list.`);
    bits += idx.toString(2).padStart(11, '0');
  });
  const key = Buffer.alloc(32);
  for (let i = 0; i < 32; i++) key[i] = parseInt(bits.slice(i * 8, i * 8 + 8), 2);
  const check = parseInt(bits.slice(256, 264), 2);
  if (createHash('sha256').update(key).digest()[0] !== check) {
    throw new Error('These words do not form a valid recovery key. Check for a typo.');
  }
  return key;
}

const hkdf = (ikm, salt, info, len) => Buffer.from(hkdfSync('sha256', ikm, salt, Buffer.from(info, 'ascii'), len));

function parseHeader(buf) {
  if (buf.length < HEADER || buf.toString('latin1', 0, 4) !== 'KCRT' || buf[4] !== 2) return null;
  return {
    raw: buf.subarray(0, HEADER),
    kind: buf[5], hasMeta: (buf[6] & 1) === 1,
    keyId: buf.subarray(8, 16), uid: buf.subarray(16, 32).toString('hex'),
    index: buf.readUInt32BE(32), count: buf.readUInt32BE(36), segSize: buf.readUInt32BE(40),
    plainLen: Number(buf.readBigUInt64BE(44)), salt: buf.subarray(52, 68), prefix: buf.subarray(68, 75),
  };
}

function gcmOpen(key, nonce, aad, sealed) {
  const d = createDecipheriv('aes-256-gcm', key, nonce);
  d.setAAD(aad);
  d.setAuthTag(sealed.subarray(sealed.length - TAG));
  return Buffer.concat([d.update(sealed.subarray(0, sealed.length - TAG)), d.final()]);
}

function nonce(prefix, i, last) {
  const n = Buffer.alloc(12);
  prefix.copy(n, 0);
  n.writeUInt32BE(i >>> 0, 7);
  n[11] = last;
  return n;
}

function openBlob(master, buf, h) {
  if (h.segSize !== SEG) throw new Error('unexpected segment size');
  const key = hkdf(master, h.salt, 'keepcrate v2 part key', 32);
  let off = HEADER, meta = null;
  if (h.hasMeta) {
    const len = buf.readUInt32BE(off); off += 4;
    meta = JSON.parse(gcmOpen(key, nonce(h.prefix, 0xffffffff, 2), h.raw, buf.subarray(off, off + len)).toString('utf8'));
    off += len;
  }
  const n = h.plainLen === 0 ? 1 : Math.ceil(h.plainLen / SEG);
  if (buf.length !== off + h.plainLen + n * TAG) throw new Error('truncated or extra data');
  const out = [];
  for (let i = 0; i < n; i++) {
    const len = Math.min(SEG, h.plainLen - i * SEG) + TAG;
    out.push(gcmOpen(key, nonce(h.prefix, i, i === n - 1 ? 1 : 0), h.raw, buf.subarray(off, off + len)));
    off += len;
  }
  return { meta, data: Buffer.concat(out) };
}

// Keep output inside --out: strip "..", drive letters and separators.
const safe = (s) => String(s).replace(/[\\/:*?"<>|\x00-\x1f]/g, '_').replace(/^\.+$/, '_') || '_';
function outPath(outDir, meta, uid) {
  const parts = String(meta?.path ?? '/').split('/').filter((p) => p && p !== '.' && p !== '..').map(safe);
  const name = safe(meta?.name ?? `unnamed-${uid}`);
  let full = resolve(outDir, ...parts, name);
  if (!full.startsWith(resolve(outDir) + sep)) throw new Error('unsafe path');
  // Two files may share a name and folder: never overwrite, add " (2)", " (3)"...
  const dot = name.lastIndexOf('.');
  const [stem, ext] = dot > 0 ? [name.slice(0, dot), name.slice(dot)] : [name, ''];
  for (let n = 2; existsSync(full); n++) full = resolve(outDir, ...parts, `${stem} (${n})${ext}`);
  return full;
}

// Reads only the 76-byte header, so a large export is never loaded whole.
function readHeaderOnly(file) {
  const fd = openSync(file, 'r');
  try {
    const b = Buffer.alloc(HEADER);
    const n = readSync(fd, b, 0, HEADER, 0);
    return parseHeader(b.subarray(0, n));
  } finally {
    closeSync(fd);
  }
}

function listFiles(p) {
  const st = statSync(p);
  if (!st.isDirectory()) return [p];
  return readdirSync(p).flatMap((n) => listFiles(join(p, n)));
}

async function main() {
  const args = process.argv.slice(2);
  const oi = args.indexOf('--out');
  if (oi < 0 || !args[oi + 1] || args.length < 3) {
    console.error('Usage: node kcrt-decrypt.mjs --out <folder> <file-or-folder> [...]');
    process.exit(2);
  }
  const outDir = args[oi + 1];
  const inputs = args.filter((_, i) => i !== oi && i !== oi + 1);
  if (process.stdin.isTTY) process.stderr.write('Type your 24 recovery words, then press Enter:\n');
  const words = await new Promise((res) => {
    let t = '';
    // Read until 24 words have arrived (the words may span several lines) or input ends.
    const count = () => t.toLowerCase().split(/\s+/).filter((w) => w && !/^\d+[.):]?$/.test(w)).length;
    process.stdin.on('data', (c) => { t += c; if (count() >= 24) { process.stdin.pause(); res(t); } });
    process.stdin.on('end', () => res(t));
  });
  const master = masterKeyFromWords(words);
  const myId = hkdf(master, Buffer.alloc(32), 'keepcrate v2 key id', 8);

  const groups = new Map();
  let skipped = 0, otherKey = 0, lists = 0;
  for (const f of inputs.flatMap(listFiles)) {
    const h = readHeaderOnly(f);
    if (!h) { skipped++; continue; }
    if (!h.keyId.equals(myId)) { otherKey++; continue; }
    if (h.kind === 2) { lists++; continue; } // file lists are not needed to recover files
    if (!groups.has(h.uid)) groups.set(h.uid, []);
    groups.get(h.uid).push({ h, f });
  }

  mkdirSync(outDir, { recursive: true });
  let ok = 0, incomplete = 0, failed = 0;
  for (const [uid, parts] of groups) {
    const count = parts[0].h.count;
    const byIndex = new Map(parts.map((p) => [p.h.index, p]));
    const missing = [...Array(count).keys()].filter((i) => !byIndex.has(i));
    if (missing.length) {
      incomplete++;
      console.log(`INCOMPLETE ${uid}: missing part(s) ${missing.map((i) => i + 1).join(', ')} of ${count}`);
      continue;
    }
    // One part (at most ~20 MB) in memory at a time; a failed part removes
    // the partial output so nothing half-written is left behind.
    let dest = null;
    try {
      for (let i = 0; i < count; i++) {
        const { h, f } = byIndex.get(i);
        const { meta, data } = openBlob(master, readFileSync(f), h);
        if (i === 0) {
          dest = outPath(outDir, meta, uid);
          mkdirSync(resolve(dest, '..'), { recursive: true });
          writeFileSync(dest, data);
        } else {
          appendFileSync(dest, data);
        }
      }
      ok++;
      console.log(`OK ${dest}`);
    } catch (e) {
      if (dest && existsSync(dest)) unlinkSync(dest);
      failed++;
      console.log(`FAILED ${uid}: ${e.message}`);
    }
  }
  console.log(`\nRecovered ${ok} file(s). Incomplete: ${incomplete}. Failed: ${failed}. ` +
    `Not Keepcrate: ${skipped}. Other key: ${otherKey}. File lists seen: ${lists}.`);
  process.exit(failed || incomplete ? 1 : 0);
}

main().catch((e) => { console.error(e.message); process.exit(1); });
