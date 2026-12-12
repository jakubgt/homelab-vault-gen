'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const core = require('../public/core.js');

const words = ['alpha', 'bravo', 'charlie', 'delta'];
const decode = (bytes) => new TextDecoder().decode(bytes);
const phrase = { count: 3 };
const profile = (mode, options) => ({ version: 1, mode, options });

function sequence(values) {
    let cursor = 0;
    const draw = (max) => {
        assert.ok(cursor < values.length, `Unexpected random draw with max=${max}`);
        const value = values[cursor++];
        assert.ok(Number.isInteger(value) && value >= 0 && value < max, `${value} must be in [0, ${max})`);
        return value;
    };
    draw.done = () => assert.equal(cursor, values.length, 'All expected random draws were consumed');
    return draw;
}

function generated(generate, options, expected, values, dictionary = words) {
    const random = sequence(values);
    const bytes = generate(options, dictionary, random);
    assert.ok(bytes instanceof Uint8Array);
    assert.equal(decode(bytes), expected);
    assert.equal(bytes.length, expected.length);
    assert.ok(!bytes.includes(0), 'No unwritten byte remains in the output');
    random.done();
}

test('password rejection discards the entire invalid candidate', () => {
    const random = sequence([0, 0, 1, 2]);
    assert.equal(decode(core.generatePasswordBytes(2, ['ab', '1'], random)), 'b1');
    random.done();
});

test('password entropy matches an independently enumerated small output space', () => {
    for (const sets of [['ab'], ['ab', '1'], ['ab', '1', '!'], ['a', 'b', '1', '!']]) {
        const pool = sets.join('');
        for (let length = sets.length; length <= 5; length++) {
            let accepted = 0;
            function enumerate(prefix) {
                if (prefix.length === length) {
                    if (sets.every((set) => [...prefix].some((char) => set.includes(char)))) accepted++;
                    return;
                }
                for (const char of pool) enumerate(prefix + char);
            }
            enumerate('');
            assert.ok(Math.abs(core.calculatePasswordEntropy(length, sets) - Math.log2(accepted)) < 1e-10);
        }
    }
});

test('password API explicitly bounds both generation and entropy', () => {
    for (const value of [0, -1, 129, 158, 170, 200, NaN, Infinity, 2.5, '24']) {
        assert.throws(() => core.generatePasswordBytes(value, ['ab']), RangeError);
        assert.throws(() => core.calculatePasswordEntropy(value, ['ab']), RangeError);
    }
    for (const count of [5, 31, 32]) {
        const sets = Array.from({ length: count }, (_, index) => String.fromCharCode(33 + index));
        assert.throws(() => core.generatePasswordBytes(32, sets), RangeError);
        assert.throws(() => core.calculatePasswordEntropy(32, sets), RangeError);
    }
    assert.equal(core.generatePasswordBytes(1, ['a']).length, 1);
    assert.equal(core.generatePasswordBytes(128, ['a']).length, 128);
    assert.equal(core.generatePasswordBytes(1, ['a', 'b']), null);
    assert.equal(core.calculatePasswordEntropy(1, ['a', 'b']), 0);
    const sets = [core.CHARS.upper, core.CHARS.lower, core.CHARS.nums, core.DEFAULT_SYMS];
    assert.ok(Number.isFinite(core.calculatePasswordEntropy(128, sets)));
});

test('random integer accepts inclusive maximum bound and rejects invalid sources', () => {
    const crypto = { getRandomValues: (target) => { target[0] = 0xffffffff; return target; } };
    assert.equal(core.getSecureRandomInt(0x100000000, crypto), 0xffffffff);
    for (const max of [NaN, Infinity, -1, 1.5, '2']) {
        assert.throws(() => core.getSecureRandomInt(max, crypto), RangeError);
    }
    assert.throws(() => core.getSecureRandomInt(2, null));
});

test('raw secrets encode and decode the exact requested random bytes in every format', () => {
    for (const byteLength of [32, 64]) {
        const expected = Uint8Array.from({ length: byteLength }, (_, index) => (index * 73 + 251) & 255);
        for (const encoding of ['hex', 'base64', 'base64url']) {
            let calls = 0;
            let working;
            const randomSource = {
                getRandomValues(target) {
                    calls++;
                    assert.ok(target instanceof Uint8Array);
                    assert.equal(target.length, byteLength);
                    working = target;
                    target.set(expected);
                    return target;
                }
            };
            const encoded = core.generateRawSecretBytes({ byteLength, encoding }, randomSource);
            assert.ok(encoded instanceof Uint8Array);
            const text = decode(encoded);
            assert.equal(text, Buffer.from(expected).toString(encoding));
            assert.deepEqual(new Uint8Array(Buffer.from(text, encoding)), expected);
            assert.equal(encoded.length, { hex: byteLength * 2, base64: Math.ceil(byteLength / 3) * 4, base64url: Math.ceil(byteLength * 4 / 3) }[encoding]);
            if (encoding === 'base64url') assert.match(text, /^[A-Za-z0-9_-]+$/);
            if (encoding === 'base64') assert.match(text, byteLength === 32 ? /[^=]=$/ : /[^=]==$/);
            assert.equal(calls, 1, 'Raw bytes require one fill with no sampling or character-class constraints');
            assert.ok(working.every((value) => value === 0), 'The original raw-byte copy is cleared');
        }
    }
});

test('raw secret defaults preserve leading zero bytes as lowercase hex', () => {
    const encoded = core.generateRawSecretBytes(undefined, {
        getRandomValues(target) { target.fill(0); target[target.length - 1] = 15; return target; }
    });
    assert.equal(decode(encoded), '0'.repeat(63) + 'f');
});

test('raw secret encoding runs without Node Buffer or browser btoa', () => {
    const sandbox = {};
    vm.runInNewContext(fs.readFileSync(path.join(__dirname, '..', 'public', 'core.js'), 'utf8'), sandbox);
    const randomSource = { getRandomValues(target) { target.fill(255); return target; } };
    assert.equal(decode(sandbox.VaultCore.generateRawSecretBytes({ byteLength: 32, encoding: 'base64' }, randomSource)), Buffer.alloc(32, 255).toString('base64'));
    assert.equal(decode(sandbox.VaultCore.generateRawSecretBytes({ byteLength: 64, encoding: 'base64url' }, randomSource)), Buffer.alloc(64, 255).toString('base64url'));
});

test('raw secret validation fails before requesting randomness', () => {
    const randomSource = { getRandomValues() { assert.fail('Invalid options must not consume randomness'); } };
    for (const options of [null, [], 'hex', 32]) {
        assert.throws(() => core.generateRawSecretBytes(options, randomSource), TypeError);
    }
    for (const byteLength of [0, 16, 31, 33, 63, 65, -1, NaN, Infinity, 32.5, '32', null]) {
        assert.throws(() => core.generateRawSecretBytes({ byteLength }, randomSource), RangeError);
    }
    for (const encoding of ['', 'HEX', 'utf8', 'base64-url', null, 64]) {
        assert.throws(() => core.generateRawSecretBytes({ encoding }, randomSource), RangeError);
    }
    for (const source of [null, {}, { getRandomValues: true }]) {
        assert.throws(() => core.generateRawSecretBytes({}, source), /cryptographically secure random source/);
    }
});

test('raw secret generation propagates random-source errors and clears a partial fill', () => {
    let working;
    assert.throws(() => core.generateRawSecretBytes({}, {
        getRandomValues(target) {
            working = target;
            target.fill(123);
            throw new Error('Random source failed');
        }
    }), /Random source failed/);
    assert.ok(working.every((value) => value === 0));
});

test('passphrases preserve title capitalization and every fixed separator', () => {
    for (const separator of ['-', '_', '.', ' ']) {
        generated(core.generatePassphraseBytes, { ...phrase, separator }, ['Alpha', 'Bravo', 'Charlie'].join(separator), [0, 1, 2]);
    }
});

test('random capitalization draws one independent bit per word only when enabled', () => {
    generated(core.generatePassphraseBytes, { ...phrase, randomizeCaps: true }, 'alpha-Bravo-charlie', [0, 0, 1, 1, 2, 0]);
    generated(core.generatePassphraseBytes, { ...phrase, capitalize: false, randomizeCaps: true }, 'alpha-bravo-charlie', [0, 1, 2]);
});

test('random passphrase separators are drawn independently', () => {
    generated(core.generatePassphraseBytes, { ...phrase, capitalize: false, separator: 'random' }, 'alpha!bravo+charlie', [0, 1, 2, 0, 11]);
});

test('fixed passphrase digits follow every word and preserve leading zeros', () => {
    generated(core.generatePassphraseBytes, { ...phrase, insertNumbers: true, numberCount: 2, randomizePositions: false },
        'Alpha09-Bravo18-Charlie27', [0, 1, 2, 0, 9, 1, 8, 2, 7]);
});

test('random digit insertion covers start, end, and overlapping shifts', () => {
    const options = { ...phrase, capitalize: false, insertNumbers: true, randomizePositions: true };
    generated(core.generatePassphraseBytes, { ...options, numberCount: 2 }, '7a-b-a3', [0, 1, 0, 0, 7, 6, 3], ['a', 'b']);
    generated(core.generatePassphraseBytes, { ...options, numberCount: 3 }, 'a89-b-a7', [0, 1, 0, 1, 9, 1, 8, 7, 7], ['a', 'b']);
});

test('passphrase entropy credits only enabled random choices', () => {
    const entropy = (options) => core.calculatePassphraseEntropy({ ...phrase, ...options }, words);
    assert.equal(entropy({}), 6);
    assert.equal(entropy({ capitalize: false, randomizeCaps: true }), 6);
    assert.equal(entropy({ capitalize: true, randomizeCaps: true }), 9);
    assert.equal(entropy({ separator: 'random' }), 6 + 2 * Math.log2(core.RANDOM_SEPARATOR_POOL.length));
    assert.equal(entropy({ insertNumbers: true, numberCount: 2, randomizePositions: false }), 6 + 6 * Math.log2(10));
    assert.equal(entropy({ insertNumbers: true, numberCount: 2, randomizePositions: true }), 6 + 2 * Math.log2(10));
    assert.equal(entropy({ insertNumbers: false, numberCount: 10, randomizePositions: false }), 6);
});

test('wordlist validation rejects malformed and duplicate entries', () => {
    for (const dictionary of [[], ['a', 'a'], ['A'], ['é'], ['a b'], ['a1'], ['-a'], ['a-'], ['a--b'], [null], [1]]) {
        assert.throws(() => core.generatePassphraseBytes(phrase, dictionary, () => 0), RangeError);
        assert.throws(() => core.calculatePassphraseEntropy(phrase, dictionary), RangeError);
        assert.throws(() => core.generateUsernameBytes({}, dictionary, () => 0), RangeError);
    }
    assert.throws(() => core.generatePassphraseBytes(phrase, 'not an array'), RangeError);
});

test('hyphen ambiguity is rejected for hyphen and random passphrase separators', () => {
    const dictionary = ['a', 'a-b', 'b'];
    for (const separator of ['-', 'random']) {
        const options = { ...phrase, separator };
        assert.throws(() => core.generatePassphraseBytes(options, dictionary), /unambiguous/);
        assert.throws(() => core.calculatePassphraseEntropy(options, dictionary), /unambiguous/);
    }
    generated(core.generatePassphraseBytes, { ...phrase, separator: '_' }, 'A_A-b_B', [0, 1, 2], dictionary);
});

test('the vendored EFF list remains uniquely decodable with every supported separator', () => {
    const source = fs.readFileSync(path.join(__dirname, '..', 'public', 'words.js'), 'utf8');
    const dictionary = vm.runInNewContext(`${source}\nWORDS;`);
    const membership = new Set(dictionary);
    assert.equal(dictionary.length, 7776);
    for (const word of dictionary) {
        for (let index = word.indexOf('-'); index !== -1; index = word.indexOf('-', index + 1)) {
            assert.ok(!membership.has(word.slice(0, index)), `Ambiguous hyphen boundary in ${word}`);
        }
    }
    assert.equal(core.calculatePassphraseEntropy({ count: 6 }, dictionary), 6 * Math.log2(7776));
    const hyphenIndex = dictionary.indexOf('drop-down');
    const random = sequence([hyphenIndex, hyphenIndex, hyphenIndex]);
    assert.equal(decode(core.generatePassphraseBytes({ count: 3, capitalize: false }, dictionary, random)), 'drop-down-drop-down-drop-down');
    random.done();
});

test('cached wordlist validation uses a private snapshot', () => {
    const dictionary = ['alpha', 'bravo'];
    generated(core.generateUsernameBytes, { count: 1, appendNumbers: false }, 'Alpha', [0], dictionary);
    dictionary[0] = 'bravo';
    dictionary.push('é');
    generated(core.generateUsernameBytes, { count: 1, appendNumbers: false }, 'Alpha', [0], dictionary);
    assert.equal(core.calculatePassphraseEntropy(phrase, dictionary), 3);
});

test('username separators, casing, digits, and no-suffix mode preserve exact output', () => {
    generated(core.generateUsernameBytes, { separator: '_' }, 'Alpha_Bravo_049', [0, 1, 0, 4, 9]);
    generated(core.generateUsernameBytes, { separator: '_', lowercase: true }, 'alpha_bravo_049', [0, 1, 0, 4, 9]);
    generated(core.generateUsernameBytes, {}, 'AlphaBravo123', [0, 1, 1, 2, 3]);
    generated(core.generateUsernameBytes, { count: 1, separator: '.', appendNumbers: false, lowercase: true }, 'alpha', [0]);
    generated(core.generateUsernameBytes, { separator: '-', appendNumbers: false }, 'Alpha-Bravo', [0, 1]);
});

test('passphrase and username options enforce integer bounds and known separators', () => {
    for (const options of [null, [], 'invalid']) {
        assert.throws(() => core.generatePassphraseBytes(options, words), TypeError);
        assert.throws(() => core.calculatePassphraseEntropy(options, words), TypeError);
        assert.throws(() => core.generateUsernameBytes(options, words), TypeError);
    }
    for (const count of [2, 21, NaN, Infinity, 3.5, '6']) {
        assert.throws(() => core.generatePassphraseBytes({ count }, words), RangeError);
        assert.throws(() => core.calculatePassphraseEntropy({ count }, words), RangeError);
    }
    for (const count of [0, 11, NaN, Infinity, 1.5, '2']) {
        assert.throws(() => core.generateUsernameBytes({ count }, words), RangeError);
    }
    for (const numberCount of [0, 11, NaN, Infinity, 1.5, '2']) {
        assert.throws(() => core.generatePassphraseBytes({ numberCount }, words), RangeError);
        assert.throws(() => core.calculatePassphraseEntropy({ numberCount }, words), RangeError);
    }
    for (const numberCount of [0, 10, NaN, Infinity, 1.5, '2']) {
        assert.throws(() => core.generateUsernameBytes({ numberCount }, words), RangeError);
    }
    for (const separator of ['', ':', '🙂', '__']) {
        assert.throws(() => core.generatePassphraseBytes({ separator }, words), RangeError);
        assert.throws(() => core.calculatePassphraseEntropy({ separator }, words), RangeError);
    }
    for (const separator of [' ', ':', 'random', '__']) {
        assert.throws(() => core.generateUsernameBytes({ separator }, words), RangeError);
    }
    assert.throws(() => core.generatePassphraseBytes({ capitalize: 'false' }, words), TypeError);
    assert.throws(() => core.generateUsernameBytes({ lowercase: 'true' }, words), TypeError);
});

test('maximum word and digit settings produce complete bounded output', () => {
    const passOptions = { count: 20, insertNumbers: true, randomizePositions: false, numberCount: 10 };
    assert.equal(decode(core.generatePassphraseBytes(passOptions, ['a'], () => 0)), Array(20).fill('A0000000000').join('-'));
    const userOptions = { count: 10, appendNumbers: true, numberCount: 9, separator: '.', lowercase: true };
    assert.equal(decode(core.generateUsernameBytes(userOptions, ['a'], () => 0)), `${Array(10).fill('a').join('.')}.000000000`);
});

test('profile validation accepts only versioned generation settings', () => {
    const settings = { upper: false, syms: false, exclude: '99' };
    const normalized = core.normalizeGenerationProfile(profile('password', settings));
    assert.equal(normalized.options.minUpper, 0);
    assert.equal(normalized.options.minSyms, 0);
    assert.equal(normalized.options.minNums, 1);
    assert.equal(normalized.options.exclude, '9');
    assert.equal(normalized.options.maxLength, null);
    assert.deepEqual(core.normalizeGenerationProfile(JSON.parse(JSON.stringify(normalized))), normalized);
    assert.throws(() => core.normalizeGenerationProfile({ ...normalized, version: 2 }), /version/);
    assert.throws(() => core.normalizeGenerationProfile({ ...normalized, result: 'secret' }), /unsupported field/);
    assert.throws(() => core.normalizeGenerationProfile(profile('raw', { result: 'secret' })), /unsupported field/);
});

test('password profiles count all legal placements and character choices under class minima', () => {
    const options = { length: 4, upper: false, lower: false, symbols: '!@', exclude: '23456789', minNums: 2, minSyms: 1, maxLength: 4 };
    const prepared = core.prepareGenerationProfile(profile('password', options));
    assert.deepEqual(core.getPasswordProfileCharsets(options), ['01', '!@']);
    assert.equal(prepared.entropy, Math.log2(160)); // (6 + 4) allocations, 2 choices at each position
    const first = sequence([0, 0, 0, 0, 0, 0, 0, 0, 0]);
    const last = sequence([159, 0, 0, 0, 0, 0, 0, 0, 0]);
    assert.equal(decode(prepared.generate(first)), '00!!');
    assert.equal(decode(prepared.generate(last)), '000!');
    first.done();
    last.done();
    assert.throws(() => core.prepareGenerationProfile(profile('password', { ...options, minNums: 4 })), /required characters/);
    assert.throws(() => core.prepareGenerationProfile(profile('password', { ...options, maxLength: 3 })), /target maximum/);
    assert.throws(() => core.prepareGenerationProfile(profile('password', { ...options, exclude: '0123456789' })), /no allowed characters/);
    assert.throws(() => core.prepareGenerationProfile(profile('password', { ...options, nums: false })), /positive minimum/);
});

test('passphrase profiles report actual range and count only word sequences that fit a cap', () => {
    const list = ['aa', 'bb', 'cccc'];
    const options = { count: 3, capitalize: false };
    const unconstrained = core.prepareGenerationProfile(profile('passphrase', options), list);
    assert.equal(unconstrained.minLength, 8);
    assert.equal(unconstrained.maxLength, 14);
    assert.equal(unconstrained.entropy, 3 * Math.log2(3));
    const capped = core.prepareGenerationProfile(profile('passphrase', { ...options, maxLength: 11 }), list);
    assert.equal(capped.minLength, 8);
    assert.equal(capped.maxLength, 10);
    assert.equal(capped.entropy, Math.log2(20)); // 8 all-short and 12 with exactly one long word
    assert.equal(capped.entropyDetails.constrained, true);
    assert.equal(capped.entropyDetails.wordListSize, 3);
    const tight = core.prepareGenerationProfile(profile('passphrase', { ...options, maxLength: 8 }), list);
    assert.equal(tight.entropyDetails.wordListSize, 2);
    assert.equal(tight.entropy, 3);
    assert.equal(decode(capped.generate(() => 0)), 'aa-aa-aa');
    assert.equal(decode(capped.generate((max) => max - 1)), 'cccc-bb-bb');
    assert.equal(decode(capped.generate(() => 0)), 'aa-aa-aa'); // the budget resets for each draw
    assert.throws(() => core.prepareGenerationProfile(profile('passphrase', { ...options, maxLength: 7 }), list), /too short/);
    const shorter = core.prepareGenerationProfile(profile('passphrase', {
        count: 3, maxWordLength: 2, randomizeCaps: true, insertNumbers: true, numberCount: 2
    }), list);
    assert.equal(shorter.minLength, 10);
    assert.equal(shorter.maxLength, 10);
    assert.deepEqual(shorter.entropyDetails, { wordBits: 3, capitalizationBits: 3, separatorBits: 0,
        digitBits: 2 * Math.log2(10), wordListSize: 2, constrained: true });
    assert.equal(shorter.entropy, 6 + 2 * Math.log2(10));
});

test('preparation shares pattern execution and enforces username and raw length caps', () => {
    const pattern = core.prepareGenerationProfile(profile('pattern', { template: 'ID-[A-C]{2}', maxLength: 5 }));
    const draw = sequence([1, 2]);
    assert.equal(decode(pattern.generate(draw)), 'ID-BC');
    draw.done();
    assert.equal(pattern.minLength, 5);
    assert.throws(() => core.prepareGenerationProfile(profile('pattern', { template: 'LITERAL', maxLength: 6 })), /output is too long/);
    assert.equal(core.prepareGenerationProfile(profile('pattern', {})).maxLength, 14);
    assert.equal(core.needsPatternTemplate(profile('pattern', { maxLength: 6 })), true);
    assert.equal(core.needsPatternTemplate(profile('pattern', { maxLength: 14 })), false);
    assert.equal(core.needsPatternTemplate(profile('pattern', { maxLength: 6, template: '[0-9]{6}' })), false);

    const username = core.prepareGenerationProfile(profile('username', { separator: '-', maxLength: 9 }), ['a', 'bb', 'cccc']);
    assert.equal(username.entropy, null);
    assert.equal(username.minLength, 7);
    assert.equal(username.maxLength, 9);
    assert.equal(decode(username.generate(() => 0)), 'A-A-000');
    const raw = core.prepareGenerationProfile(profile('raw', { encoding: 'base64url', maxLength: 43 }));
    assert.equal(raw.entropy, 256);
    assert.equal(decode(raw.generate(() => 0)), 'A'.repeat(43));
    assert.throws(() => core.prepareGenerationProfile(profile('raw', { encoding: 'base64url', maxLength: 42 })), /target maximum/);
});
