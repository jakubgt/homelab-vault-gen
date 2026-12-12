#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { once } = require('node:events');
const core = require('../public/core.js');

const HELP = `Homelab Vault — dependency-free local credential generation (Node.js 22+)

Usage: node cli/vault.cjs [password|passphrase|username|pattern|raw] [options]
       node cli/vault.cjs --profile FILE [--count N] [--template-stdin]

Common:     --count N          1–1000 results, one exact value per line (default 1)
            --profile FILE     Use a version 1 generation profile exported by the browser
Password:   --length N         4–128 characters (default 24)
            --no-symbols       Uppercase, lowercase, and digits only
            --config-friendly  Use ._-+= as the symbol pool
Passphrase: --words N          3–20 EFF words (default 6)
            --separator CHAR   One of - _ . or space (default -)
Username:   --words N          1–10 EFF words (default 2)
            --digits N         1–9 suffix digits (default 3)
            --lowercase        Lowercase words
            --separator CHAR   One of - _ . or empty (default empty)
Pattern:    --template VALUE   Printable-ASCII generation template, max 512 characters
            --template-stdin   Read a template from stdin, also for a Pattern profile without one
Raw:        --bytes N          32 or 64 random bytes (default 32)
            --encoding FORMAT  hex, base64, or base64url (default hex)
Other:      --help             Show this help
            --version          Show the source package version

Output is plaintext. Redirect or pipe it only to a destination you trust.
Templates describe generation rules; never put an existing secret in an argument.
No credentials are stored, copied to the clipboard, or sent over the network.
`;

function fail(message) { throw new Error(message); }

function integer(value, name, min, max) {
    if (!/^[1-9][0-9]*$/.test(value || '')) fail(`${name} must be an integer from ${min} to ${max}.`);
    const number = Number(value);
    if (!Number.isSafeInteger(number) || number < min || number > max) fail(`${name} must be an integer from ${min} to ${max}.`);
    return number;
}

function parse(argv) {
    if (argv.length === 1 && argv[0] === '--help') return { help: true };
    if (argv.length === 1 && argv[0] === '--version') return { version: true };
    const input = [...argv];
    const hasMode = Boolean(input[0] && !input[0].startsWith('--'));
    const mode = hasMode ? input.shift() : 'password';
    if (!['password', 'passphrase', 'username', 'pattern', 'raw'].includes(mode)) fail('Unknown generation mode. Use --help for usage.');
    const allowed = {
        password: ['--length', '--no-symbols', '--config-friendly'],
        passphrase: ['--words', '--separator'],
        username: ['--words', '--digits', '--separator', '--lowercase'],
        pattern: ['--template', '--template-stdin'],
        raw: ['--bytes', '--encoding']
    };
    const flags = new Set(['--no-symbols', '--config-friendly', '--lowercase', '--template-stdin']);
    const options = { mode, count: 1 };
    const seen = new Set();
    while (input.length) {
        const flag = input.shift();
        const profileInput = !hasMode && flag === '--template-stdin' && argv.includes('--profile');
        if (flag !== '--count' && flag !== '--profile' && !profileInput && !allowed[mode].includes(flag)) fail('Unknown option for this mode. Use --help for usage.');
        if (seen.has(flag)) fail('Duplicate options are not allowed.');
        seen.add(flag);
        if (flags.has(flag)) options[flag.slice(2)] = true;
        else {
            if (!input.length || input[0].startsWith('--')) fail('An option is missing its value.');
            options[flag.slice(2)] = input.shift();
        }
    }
    options.count = integer(String(options.count), '--count', 1, 1000);
    if (seen.has('--profile')) {
        if (hasMode || [...seen].some(flag => !['--profile', '--count', '--template-stdin'].includes(flag))) {
            fail('--profile accepts only --count and, for a missing pattern, --template-stdin.');
        }
        if (!options.profile) fail('--profile requires a file path.');
        return options;
    }
    if (mode === 'password') {
        options.length = integer(options.length ?? '24', '--length', 4, 128);
        if (options['no-symbols'] && options['config-friendly']) fail('Choose either --no-symbols or --config-friendly.');
    } else if (mode === 'passphrase' || mode === 'username') {
        options.words = integer(options.words ?? (mode === 'passphrase' ? '6' : '2'), '--words', mode === 'passphrase' ? 3 : 1, mode === 'passphrase' ? 20 : 10);
        options.separator = options.separator === undefined ? (mode === 'passphrase' ? '-' : '') : options.separator;
        const choices = mode === 'passphrase' ? ['-', '_', '.', ' '] : ['', '-', '_', '.'];
        if (!choices.includes(options.separator)) fail('Unsupported separator. Use --help for allowed values.');
        if (mode === 'username') options.digits = integer(options.digits ?? '3', '--digits', 1, 9);
    } else if (mode === 'raw') {
        options.bytes = integer(options.bytes ?? '32', '--bytes', 32, 64);
        if (![32, 64].includes(options.bytes)) fail('--bytes must be 32 or 64.');
        options.encoding = options.encoding ?? 'hex';
        if (!['hex', 'base64', 'base64url'].includes(options.encoding)) fail('--encoding must be hex, base64, or base64url.');
    } else if (seen.has('--template') === seen.has('--template-stdin') || options.template === '') {
        fail('Pattern mode requires exactly one of --template or --template-stdin.');
    }
    return options;
}

function loadWords() {
    const source = fs.readFileSync(path.join(__dirname, '..', 'public', 'words.js'), 'utf8').trim();
    // Parse only the vendored data declaration; never evaluate JavaScript.
    const match = /^const WORDS = (\[(?:\s*'[a-z-]+'\s*,?)*\]);$/.exec(source);
    if (!match) fail('The bundled EFF wordlist is not in its expected data format.');
    const words = JSON.parse(match[1].replace(/'/g, '"'));
    if (words.length !== 7776 || new Set(words).size !== 7776) fail('The bundled EFF wordlist is incomplete.');
    return words;
}

async function readTemplate(stream) {
    const chunks = [];
    let length = 0;
    for await (const chunk of stream) {
        length += chunk.length;
        if (length > 514) fail('The template exceeds the 512-character limit.');
        chunks.push(chunk);
    }
    return Buffer.concat(chunks).toString('utf8').replace(/\r?\n$/, '');
}

function readProfile(filename) {
    const maxBytes = 16 * 1024;
    const contents = Buffer.alloc(maxBytes + 1);
    let descriptor;
    try {
        if (!fs.statSync(filename).isFile()) fail('The profile must be a regular JSON file.');
        descriptor = fs.openSync(filename, 'r');
        let offset = 0;
        while (offset < contents.length) {
            const length = fs.readSync(descriptor, contents, offset, contents.length - offset, null);
            if (length === 0) break;
            offset += length;
        }
        if (offset > maxBytes) fail('The profile exceeds the maximum size.');
        return JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(contents.subarray(0, offset)));
    } catch {
        fail('Read a regular UTF-8 JSON profile file of at most 16 KiB.');
    } finally {
        if (descriptor !== undefined) fs.closeSync(descriptor);
        contents.fill(0);
    }
}

function optionsProfile(options) {
    const profile = { version: 1, mode: options.mode, options: {} };
    if (options.mode === 'password') {
        profile.options = {
            length: options.length,
            syms: !options['no-symbols'],
            symbols: options['config-friendly'] ? core.CONFIG_FRIENDLY_SYMS : core.DEFAULT_SYMS
        };
    } else if (options.mode === 'passphrase') {
        profile.options = { count: options.words, separator: options.separator };
    } else if (options.mode === 'username') {
        profile.options = { count: options.words, separator: options.separator, numberCount: options.digits, lowercase: Boolean(options.lowercase) };
    } else if (options.mode === 'raw') {
        profile.options = { byteLength: options.bytes, encoding: options.encoding };
    } else {
        profile.options = { template: options.template };
    }
    return profile;
}

function generator(options, input) {
    try {
        const profile = core.normalizeGenerationProfile(input);
        const words = ['passphrase', 'username'].includes(profile.mode) ? loadWords() : undefined;
        return core.prepareGenerationProfile(profile, words).generate;
    } catch (error) {
        if (options.profile) fail('The version 1 generation profile is invalid or its constraints cannot be met.');
        if (options.mode === 'pattern') fail('The template is invalid. Check the documented pattern syntax.');
        throw error;
    }
}

async function main(argv, stdin = process.stdin, stdout = process.stdout) {
    const options = parse(argv);
    if (options.help) { stdout.write(HELP); return; }
    if (options.version) {
        const source = fs.readFileSync(path.join(__dirname, '..', 'public', 'version.js'), 'utf8');
        const match = /\bversion:\s*['"]([0-9]+\.[0-9]+\.[0-9]+)['"]/.exec(source);
        if (!match) fail('The bundled version metadata is invalid.');
        stdout.write(match[1] + '\n');
        return;
    }
    if (!globalThis.crypto || typeof globalThis.crypto.getRandomValues !== 'function') fail('Node.js 22 or newer with Web Crypto support is required.');
    const input = options.profile ? readProfile(options.profile) : optionsProfile(options);
    if (options['template-stdin']) {
        if (options.profile && (input?.mode !== 'pattern' || !input.options ||
                typeof input.options !== 'object' || Array.isArray(input.options) || Object.hasOwn(input.options, 'template'))) {
            fail('Only a Pattern profile without a template accepts --template-stdin.');
        }
        input.options.template = await readTemplate(stdin);
    } else if (core.needsPatternTemplate(input)) {
        fail('This profile needs a shorter pattern. Provide it with --template-stdin.');
    }
    const generate = generator(options, input);
    let total = 0;
    for (let index = 0; index < options.count; index++) {
        const bytes = generate();
        if (!(bytes instanceof Uint8Array)) fail('Generation failed.');
        try {
            total += bytes.length + 1;
            if (total > 1024 * 1024) fail('Output exceeds the 1 MiB limit.');
            // Copy before wiping the working buffer: a pipe may flush asynchronously.
            const line = Buffer.alloc(bytes.length + 1);
            line.set(bytes);
            line[line.length - 1] = 10;
            if (!stdout.write(line)) await once(stdout, 'drain');
        } finally { bytes.fill(0); }
    }
}

if (require.main === module) {
    process.stdout.on('error', error => {
        if (error.code === 'EPIPE') process.exit(0);
        process.stderr.write('Unable to write credential output.\n');
        process.exit(1);
    });
    main(process.argv.slice(2)).catch(error => {
        // Controlled messages omit user-supplied templates and generated output.
        process.stderr.write(`Homelab Vault: ${error.message}\n`);
        process.exitCode = 1;
    });
}

module.exports = { main, parse, loadWords };
