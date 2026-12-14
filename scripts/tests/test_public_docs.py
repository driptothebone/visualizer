"""Public documentation links, export coverage and current setup contracts.

No app launch, credentials, provider requests or listener is needed. The
`visualizer` checks read the command table and the settings catalogue from the
Swift sources, so they need no build either. When a fresh debug build of the
CLI exists, one more check runs it (against a socket that does not exist, so
it never reaches a running app) to prove this file's copy of the parser agrees
with the real one.
"""
import ipaddress
import json
import os
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text()


def exports():
    return [line.strip() for line in read('scripts/release-allowlist.txt').splitlines()
            if line.strip() and not line.startswith('#')]


def public_docs():
    return ['README.md', 'AGENTS.md', 'USER_GUIDE.md'] + [
        path for path in exports() if path.startswith('docs/') and path.endswith('.md')]


def anchors(text):
    result = set()
    counts = {}
    for title in re.findall(r'^#{1,6}\s+(.+)$', text, re.M):
        slug = re.sub(r'[^\w\- ]', '', title.lower()).replace(' ', '-')
        count = counts.get(slug, 0)
        result.add(slug if count == 0 else f'{slug}-{count}')
        counts[slug] = count + 1
    result.update(re.findall(r'(?:id|name)="([^"]+)"', text))
    return result


# ---------------------------------------------------------------------------
# The `visualizer` command table and settings catalogue, read from Swift.

COMMANDS_SWIFT = 'Sources/ClaudeVisualizerCore/VisualizerCommands.swift'
SETTINGS_SWIFT = 'Sources/ClaudeVisualizerCore/SettingsCatalog.swift'
KEYS_SWIFT = 'Sources/ClaudeVisualizerCore/AccessKeys.swift'


def _quoted(text):
    return tuple(re.findall(r'"([^"]+)"', text))


def _masked(source):
    """The source with every string literal's contents blanked (same length,
    interpolations included), so brackets and call names inside strings are
    never mistaken for code."""
    out, stack, index = [], [], 0
    while index < len(source):
        char = source[index]
        before = len(stack)
        top = stack[-1] if stack else None
        width = 1
        if top == 'string':
            if char == '\\':
                width = 2
                if source[index + 1:index + 2] == '(':
                    stack.append(['interpolation', 1])
            elif char == '"':
                stack.pop()
        elif char == '"':
            stack.append('string')
        elif top is not None:
            top[1] += {'(': 1, ')': -1}.get(char, 0)
            if top[1] == 0:
                stack.pop()
        delimiter = char == '"' and width == 1 and min(before, len(stack)) == 0
        if before == 0 or delimiter:
            out.append(char)
        else:
            out.append(''.join('\n' if c == '\n' else 'x' for c in source[index:index + width]))
        index += width
    return ''.join(out)


def _calls(source, name):
    """The argument text of every `name(...)` call in `source`, in order."""
    masked = _masked(source)
    result = []
    for match in re.finditer(r'(?<![\w.])' + re.escape(name) + r'\(', masked):
        depth, index = 1, match.end()
        while depth:
            depth += {'(': 1, '[': 1, ')': -1, ']': -1}.get(masked[index], 0)
            index += 1
        result.append(source[match.end():index - 1])
    return result


def _arguments(text):
    """A call's arguments, split at top-level commas, as (label or None, value)."""
    masked = _masked(text)
    parts, depth, begin = [], 0, 0
    for index, char in enumerate(masked):
        depth += {'(': 1, '[': 1, '{': 1, ')': -1, ']': -1, '}': -1}.get(char, 0)
        if char == ',' and depth == 0:
            parts.append(text[begin:index])
            begin = index + 1
    parts.append(text[begin:])
    result = []
    for part in (part.strip() for part in parts):
        if not part:
            continue
        label = re.match(r'([A-Za-z_]\w*):\s*(.*)$', part, re.S)
        result.append((label.group(1), label.group(2).strip()) if label else (None, part))
    return result


def _static_list(source, name):
    match = re.search(rf'static let {name}(?::\s*\[\w+\])?\s*=\s*\[', source)
    assert match, f'static list {name} not found'
    masked = _masked(source)
    depth, index = 1, match.end()
    while depth:
        depth += {'[': 1, ']': -1}.get(masked[index], 0)
        index += 1
    return source[match.end():index - 1]


def _choices(expression):
    """The values a `choices:` (or a setting kind's) expression names."""
    expression = expression.strip()
    if expression.startswith('['):
        return list(_quoted(expression))
    if expression == 'onOff':
        return list(_quoted(_static_list(read(COMMANDS_SWIFT), 'onOff')))
    if expression == 'SettingsCatalog.pages':
        return list(_quoted(_static_list(read(SETTINGS_SWIFT), 'pages')))
    if expression in ('modes', 'sections'):
        return list(_quoted(_static_list(read(SETTINGS_SWIFT), expression)))
    if expression == r'AccessKeyScope.allCases.map(\.rawValue)':
        body = read(KEYS_SWIFT)
        body = body[body.index('public enum AccessKeyScope'):]
        body = body[:body.index('\n}')]
        return [raw or name for name, raw in re.findall(r'^\s*case (\w+)(?: = "([^"]+)")?\s*$', body, re.M)]
    raise AssertionError(f'test_public_docs.py does not know the choices {expression!r}; teach _choices()')


def _option_specs(expression, source):
    if not expression.startswith('['):
        expression = '[' + _static_list(source, expression) + ']'
    options = []
    for call in _calls(expression, 'CLIOptionSpec'):
        args = _arguments(call)
        labels = dict(arg for arg in args if arg[0])
        options.append({'name': _quoted(args[0][1])[0], 'valued': 'value' in labels,
                        'repeatable': labels.get('repeatable') == 'true',
                        'choices': _choices(labels['choices']) if 'choices' in labels else None,
                        # Older spellings (#138 `--other-mac`) the parser files under `name`.
                        'aliases': list(_quoted(labels['aliases'])) if 'aliases' in labels else []})
    return options


def _argument_specs(expression):
    arguments = []
    for call in _calls(expression, 'CLIArgumentSpec'):
        args = _arguments(call)
        labels = dict(arg for arg in args if arg[0])
        arguments.append({'name': _quoted(args[0][1])[0], 'required': labels.get('required') != 'false',
                          'choices': _choices(labels['choices']) if 'choices' in labels else None})
    return arguments


def command_table():
    """Every entry of `VisualizerCommands.all`, in order, as dicts: id, words,
    aliases, arguments [{name, required, choices}], options [{name, valued,
    repeatable, choices, aliases}] and fixed (the spelling's fixedArgs)."""
    source = read(COMMANDS_SWIFT)
    table = source[source.index('public static let all: [CLICommandSpec] = ['):]
    table = table[:table.index('\n    ]\n')]
    switch = source[source.index('static func networkSwitch('):]
    switch = switch[:switch.index('\n    }\n')]
    # A network switch is one on|off argument with the setting id fixed.
    assert 'arguments: [CLIArgumentSpec("value", "on or off", choices: onOff)]' in switch, switch
    assert 'fixedArgs: ["id": setting]' in switch, switch
    masked = _masked(table)
    starts = sorted(m.start() for m in re.finditer(r'(?<![\w.])(?:CLICommandSpec|networkSwitch)\(', masked))
    entries = []
    for begin in starts:
        is_switch = table.startswith('networkSwitch(', begin)
        call = _calls(table[begin:], 'networkSwitch' if is_switch else 'CLICommandSpec')[0]
        args = _arguments(call)
        plain = [value for label, value in args if label is None]
        labels = dict(arg for arg in args if arg[0])
        entry = {'id': _quoted(plain[0])[0], 'words': list(_quoted(plain[1])), 'aliases': [], 'fixed': {}}
        if 'aliases' in labels:
            entry['aliases'] = [list(_quoted(alias)) for alias in re.findall(r'\[([^\[\]]*)\]', labels['aliases'])]
        if is_switch:
            entry.update(arguments=[{'name': 'value', 'required': True, 'choices': _choices('onOff')}],
                         options=[], fixed={'id': _quoted(plain[2])[0]})
        else:
            entry['arguments'] = _argument_specs(labels.get('arguments', '[]'))
            entry['options'] = _option_specs(labels.get('options', '[]'), source)
            entry['fixed'] = dict(re.findall(r'"([\w-]+)":\s*"([^"]*)"', labels.get('fixedArgs', '')))
        entries.append(entry)
    return entries


def setting_specs():
    """{setting id: (kind, allowed values or None)} from `SettingsCatalog.all`.
    Kinds: bool, enum, time, list, lan, tailscale, text, folder."""
    source = read(SETTINGS_SWIFT)
    body = source[source.index('public static let all: [SettingSpec] = {'):]
    body = body[:body.index('}()')]
    sections = _choices('sections')

    def kind(expression):
        expression = expression.strip()
        simple = {'.bool': ('bool', ['on', 'off']), '.time': ('time', None),
                  '.lanAddress': ('lan', None), '.tailscaleAddress': ('tailscale', None),
                  '.projectAssignments': ('project-assignments', None),
                  '.text': ('text', None), '.folder': ('folder', None)}
        if expression in simple:
            return simple[expression]
        match = re.fullmatch(r'\.(enumeration|orderedList)\((.*)\)', expression, re.S)
        assert match, f'test_public_docs.py does not know the setting kind {expression!r}'
        return ('enum' if match.group(1) == 'enumeration' else 'list', _choices(match.group(2)))

    specs = {}

    def add(name_expression, prefix, spec_kind):
        names = ([_quoted(name_expression)[0] + section for section in sections]
                 if '+ section' in name_expression else [(_quoted(name_expression) or ('',))[0]])
        for name in names:
            specs[prefix(name)] = spec_kind

    for call in _calls(body, 'display'):
        args = [value for _, value in _arguments(call)]
        add(args[0], lambda name: 'display.' + name, kind(args[3]))
    for call in _calls(body, 'notification'):
        add(_arguments(call)[0][1], lambda name: 'notifications.' + name, kind('.bool'))
    for call in _calls(body, 'network'):
        args = [value for _, value in _arguments(call)]
        add(args[0], lambda name: 'network' + ('.' + name if name else ''), kind(args[3] if len(args) > 3 else '.bool'))
    for call in _calls(body, 'SettingSpec'):
        plain = [value for label, value in _arguments(call) if label is None]
        add(plain[0], lambda name: name, kind(plain[3]))
    return specs


def setting_ids():
    return set(setting_specs())


# ---------------------------------------------------------------------------
# A copy of the CLI parser's rules (`VisualizerCLIParser.parse` and
# `.validate`), so a documented line that the real tool would refuse with a
# usage error (exit 2, or 6 for an unknown setting) fails here, without a build.

INT_MAX = 2 ** 63 - 1  # Swift's `Int.max` on a 64-bit Mac


def is_placeholder(word):
    """`<name>`, `<other machine's Tailscale IP>`: a value the reader fills in."""
    return word.startswith('<') and word.endswith('>') and len(word) > 2


def setting_value_problem(spec, text):
    """Why `SettingsCatalog.parse` refuses `text`, or None."""
    kind, allowed = spec
    raw = text.strip()
    if kind == 'bool':
        return None if raw.lower() in ('on', 'true', 'yes', '1', 'off', 'false', 'no', '0') else 'takes on or off'
    if kind == 'enum':
        return None if raw.lower() in [value.lower() for value in allowed] else f'takes {", ".join(allowed)}'
    if kind == 'time':
        parts = raw.split(':')
        if (len(parts) == 2 and re.fullmatch(r'[0-9]{1,2}', parts[0]) and re.fullmatch(r'[0-9]{2}', parts[1])
                and int(parts[0]) <= 23 and int(parts[1]) <= 59):
            return None
        return 'takes a time as HH:MM'
    if kind == 'list':
        items = [item.strip() for item in raw.split(',') if item.strip()]
        lowered = [item.lower() for item in items]
        if not items or len(set(lowered)) != len(lowered):
            return 'takes each value at most once, at least one'
        known = [value.lower() for value in allowed]
        return None if all(item in known for item in lowered) else f'takes a list of {", ".join(allowed)}'
    if kind in ('lan', 'tailscale'):
        return None if raw == '' or address_scope(raw) == kind else f'takes a {kind} IP address'
    if kind == 'text':
        return None if len(raw) <= 32 and '\n' not in raw else 'takes a name of at most 32 characters'
    if kind == 'folder':
        return None if raw == '' or raw == '~' or raw.startswith(('/', '~/')) else 'takes an absolute folder or ~/folder'
    raise AssertionError(kind)


def address_scope(raw):
    """`DashboardNetworkScope.classify` of an address as `peer address` and the
    address settings take it, or None. `SettingsCatalog.parse` brackets a bare
    IPv6 literal; `PeerRules.stateURL` then reads it with an optional `http://`
    in front, an optional port and an optional trailing `/`."""
    text = raw.strip()
    if not text or ' ' in text:
        return None
    if ':' in text and not text.startswith('['):
        try:
            ipaddress.IPv6Address(text)
            text = '[' + text + ']'
        except ValueError:
            pass
    if '://' in text:
        if not text.lower().startswith('http://'):
            return None
        text = text[len('http://'):]
    if text.endswith('/'):
        text = text[:-1]
    parts = re.fullmatch(r'(\[[^\[\]/@?#]+\]|[^:\[\]/@?#]+)(?::([0-9]*))?', text)
    if not parts or (parts.group(2) and not 0 < int(parts.group(2)) <= 65535):
        return None
    try:
        address = ipaddress.ip_address(unquote(parts.group(1).strip('[]')))
    except ValueError:
        return None
    if address.version == 6 and address.ipv4_mapped:
        address = address.ipv4_mapped
    if address.version == 4:
        if address in ipaddress.ip_network('100.64.0.0/10'):
            return 'tailscale'
        if any(address in ipaddress.ip_network(net) for net in ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')):
            return 'lan'
        return None
    if address in ipaddress.ip_network('fd7a:115c:a1e0::/48'):
        return 'tailscale'
    return 'lan' if address in ipaddress.ip_network('fc00::/7') else None


CROCKFORD = '0123456789abcdefghjkmnpqrstvwxyz'
# The shortest unbroken run of ASCII letters and digits, mixing both, that
# makes a key name look like a provider key (DeepSeek's have 32 hex characters
# after a short prefix). Ordinary names such as "iphone15promax2024" stay below it.
SECRET_NAME_RUN = 24


def access_key_canonical(text):
    """`AccessKeySecret.canonical`: the spelling a generated key is hashed
    under (case, whitespace, dashes and underscores ignored; i/l read as 1 and
    o as 0), or None when `text` is not shaped like one."""
    if len(text.encode()) > 512:
        return None
    folded = ''.join({'i': '1', 'l': '1', 'o': '0'}.get(char, char)
                     for char in text.lower() if not (char.isspace() or char in '-_'))
    body = folded[2:]
    if folded.startswith('vz') and len(body) == 24 and all(char in CROCKFORD for char in body):
        return folded
    return None


def looks_like_provider_key(name):
    """An unbroken run of at least `SECRET_NAME_RUN` ASCII letters and digits
    that mixes both."""
    return any(len(run) >= SECRET_NAME_RUN and re.search('[A-Za-z]', run) and re.search('[0-9]', run)
               for run in re.findall('[A-Za-z0-9]+', name))


def valid_key_name(name):
    """`AccessKeyStore.isValidName`: the allowed characters and length, and
    never a name shaped like a secret (an access key or a provider key)."""
    return (bool(re.fullmatch(r'[a-z0-9][a-z0-9._-]{0,39}', name))
            and access_key_canonical(name) is None and not looks_like_provider_key(name))


def valid_expiry(text):
    """`AccessKeyExpiry.parse`, without the clock."""
    value = text.strip(' ').lower()
    if value in ('', 'never', 'none'):
        return True
    if re.fullmatch(r'[+]?[0-9]+[hdw]', value):
        return 0 < int(value[:-1]) <= 3650
    date = re.fullmatch(r'([0-9]{4})-([0-9]{2})-([0-9]{2})', value)
    if date:
        try:
            datetime(int(date.group(1)), int(date.group(2)), int(date.group(3)))
            return True
        except ValueError:
            return False
    return bool(re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})',
                             text.strip(' ')))


def invocation_problem(arguments, table, settings):
    """Why `visualizer <arguments>` would be refused before reaching the app
    (a usage error), or None. Placeholders (`<name>`) stand for any value."""
    valued = {name for spec in table for option in spec['options'] if option['valued']
              for name in [option['name']] + option['aliases']}
    spellings = [(tuple(spelling), spec) for spec in table for spelling in [spec['words']] + spec['aliases']]
    groups = {spelling[:length] for spelling, _ in spellings for length in range(1, len(spelling))}

    def match(words):
        best = None
        for spelling, spec in spellings:
            if tuple(words[:len(spelling)]) == spelling and len(spelling) > (best[0] if best else 0):
                best = (len(spelling), spec)
        return best

    def help_topic_exists(words):
        if tuple(words) in groups:
            return True
        found = match(words)
        return bool(found) and len(words) - found[0] <= len(found[1]['arguments'])

    asks_help, positional, options, token_error, end = False, [], [], None, False
    index = 0
    while index < len(arguments):
        token = arguments[index]
        index += 1
        if end or token == '-' or not token.startswith('-'):
            positional.append(token)
            continue
        if token == '--':
            end = True
        elif token in ('-h', '--help'):
            asks_help = True
        elif token in ('--json', '--yes'):
            pass
        elif not token.startswith('--'):
            token_error = token_error or f'unknown option {token}'
        else:
            name, has_inline, inline = token[2:].partition('=')
            if name in ('json', 'yes', 'help'):
                token_error = token_error or f'--{name} takes no value'
            elif name == 'socket' or name in valued:
                value = inline if has_inline else None
                if value is None and index < len(arguments):
                    value, index = arguments[index], index + 1
                if value is None:
                    token_error = token_error or f'--{name} needs a value'
                elif name != 'socket':
                    options.append((name, value, bool(has_inline)))
            else:
                options.append((name, inline if has_inline else None, bool(has_inline)))

    if positional and is_placeholder(positional[0]):
        return None
    if not positional and len(options) == 1 and options[0][0] == 'version' and options[0][1] is None:
        return None
    if positional and positional[0] == 'help':
        words = positional[1:]
        return None if not words or help_topic_exists(words) else 'no help for these words'
    if not positional:
        if token_error and not asks_help:
            return token_error
        return None if asks_help or not options else 'options but no command'
    if asks_help:
        return None if help_topic_exists(positional) else 'no help for these words'

    found = match(positional)
    if not found:
        return 'unknown command'
    consumed, spec = found
    leftover = positional[consumed:]
    if leftover and tuple(positional[:consumed + 1]) in groups:
        return 'unfinished command'
    if token_error:
        return token_error
    if len(leftover) > len(spec['arguments']):
        return 'extra word'
    named = {}
    for position, argument in enumerate(spec['arguments']):
        if position >= len(leftover):
            if argument['required']:
                return f'missing <{argument["name"]}>'
            continue
        value = leftover[position]
        if argument['choices'] and not is_placeholder(value):
            choice = next((c for c in argument['choices'] if c.lower() == value.lower()), None)
            if choice is None:
                return f'<{argument["name"]}> takes {", ".join(argument["choices"])}'
            value = choice
        named[argument['name']] = value
    given = {}
    for name, value, inline in options:
        option = next((o for o in spec['options'] if o['name'] == name or name in o['aliases']), None)
        if option is None:
            return f'{" ".join(spec["words"])} has no option --{name}'
        if not option['valued']:
            if inline:
                return f'--{name} takes no value'
            given[name] = True
            continue
        value = value or ''
        if option['choices'] and not is_placeholder(value):
            choice = next((c for c in option['choices'] if c.lower() == value.lower()), None)
            if choice is None:
                return f'--{name} takes {", ".join(option["choices"])}'
            value = choice
        if option['repeatable']:
            given.setdefault(name, []).append(value)
        elif name in given:
            return f'--{name} given twice'
        else:
            given[name] = value
    return _invocation_value_problem(spec, named, given, settings)


def _invocation_value_problem(spec, named, given, settings):
    """`VisualizerCLIParser.validate`: the values the CLI judges without the app."""
    command = spec['id']
    if command not in ('usage', 'series'):
        for name in ('weeks', 'limit', 'page-size', 'last'):
            text = given.get(name)
            if isinstance(text, str) and not is_placeholder(text):
                # Swift's `Int(text)`: a 64-bit number, so a longer one is refused.
                if not re.fullmatch(r'[+-]?[0-9]+', text) or not 0 < int(text) <= INT_MAX:
                    return f'--{name} takes a whole number above zero'
    if command in ('settings.get', 'settings.set'):
        setting = named.get('id', spec['fixed'].get('id', ''))
        if is_placeholder(setting):
            return None
        if setting not in settings:
            return f'no setting {setting}'
        value = named.get('value', spec['fixed'].get('value'))
        if command == 'settings.set' and value is not None and not is_placeholder(value):
            problem = setting_value_problem(settings[setting], value)
            if problem:
                return f'{setting} {problem}'
    elif command == 'settings.reset':
        setting, page = named.get('id'), given.get('page')
        if setting is not None and page is not None:
            return 'a setting id or --page, not both'
        if setting is None and page is None:
            return 'settings reset needs a setting id or --page'
        if setting is not None and not is_placeholder(setting) and setting not in settings:
            return f'no setting {setting}'
    elif command == 'keys.create':
        name = named.get('name', '')
        if not is_placeholder(name) and not valid_key_name(name):
            return 'not a valid key name'
        if not given.get('scope'):
            return 'keys create needs --scope'
        expires = given.get('expires')
        if expires is not None and not is_placeholder(expires) and not valid_expiry(expires):
            return '--expires takes never, 30d, 12h, 2w, YYYY-MM-DD or an ISO time'
    elif command == 'keys.rename':
        new = named.get('new', '')
        if not is_placeholder(new) and not valid_key_name(new):
            return 'not a valid key name'
    elif command == 'peer.address':
        lan, tailscale = given.get('lan'), given.get('tailscale')
        if lan is None and tailscale is None:
            return 'peer address needs --lan, --tailscale or both'
        for value, kind in ((lan, 'lan'), (tailscale, 'tailscale')):
            if value is not None and not is_placeholder(value):
                problem = setting_value_problem((kind, None), value)
                if problem:
                    return f'--{kind} {problem}'
    elif command == 'budgets.set':
        amount = named.get('usd', '')
        if not is_placeholder(amount) and not re.fullmatch(r'[0-9]+(\.[0-9]{1,2})?', amount.strip(' ')):
            return 'budgets set takes an amount such as 25 or 12.50'
    return None


SHELL_FENCES = {'sh', 'bash', 'shell', 'zsh', 'console'}


def shell_lines(text):
    """Lines inside ```sh-style fences (fences may be indented in lists)."""
    language = None
    for line in text.splitlines():
        fence = re.match(r'^\s*```(\w*)\s*$', line)
        if fence:
            language = None if language is not None else fence.group(1)
            continue
        if language in SHELL_FENCES:
            yield line.strip()


def _is_redirect(word):
    return (word == '<' or word.startswith('>') or word.startswith('&>') or bool(re.match(r'^[0-9]+>', word))
            or (word.startswith('<') and not is_placeholder(word)))


def visualizer_invocations(line):
    """The argument lists of every `visualizer` command on one shell line, as
    the shell would pass them (quotes removed, redirects dropped), with each
    `<placeholder>` kept as one word."""
    line = re.sub(r'(^|\s)#.*$', '', line)
    for segment in re.split(r'\|\||&&|\||;', line):
        segment = re.sub(r'<[^<>\s][^<>]*>', lambda m: '<' + re.sub(r'\W+', '-', m.group(0)[1:-1]) + '>', segment)
        try:
            words = shlex.split(segment)
        except ValueError:
            words = segment.split()
        if words and words[0].startswith('('):
            words[0] = words[0][1:]
        if words and segment.count(')') > segment.count('('):
            words[-1] = words[-1].rstrip(')')
        while words and re.match(r'^[A-Za-z_][A-Za-z0-9_]*=', words[0]):
            words.pop(0)
        if words and re.fullmatch(r'(?:~/\.local/bin/|\$HOME/\.local/bin/)?visualizer', words[0]):
            arguments = []
            for word in words[1:]:
                if _is_redirect(word):
                    break
                arguments.append(word)
            yield arguments


# A name shaped like a provider key: a short prefix, then 32 hex characters
# (built here so this public file never spells a key prefix out).
PROVIDER_KEY_NAME = 's' + 'k-' + '3f9a' * 8

# Lines the real CLI refuses with a usage error, each for a different rule,
# and lines it accepts. The docs check must agree on every one.
REFUSED_LINES = [
    'keys create phone',                                  # --scope is required
    'status --frob',                                       # unknown option
    'network dashboard tailscale-require-key maybe',
    'settings set network.dashboard.tailscale-require-key maybe',
    'network dashboard maybe',                             # on or off only
    'settings set display.theme purple',                   # not one of the setting's values
    'keys frobnicate',                                     # unknown command
    'overview',                                            # the retired visualizer-api's own word
    'keys create scripts --scope api-read',                # the retired agent API's scope
    'peer key',                                            # unfinished command
    'help nope',                                           # no help topic
    'network dashboard maybe on',                          # extra word
    'keys create phone --scope admin',                     # not a scope
    'keys create Phone --scope dashboard',                 # names are lowercase
    'keys create phone --scope dashboard --expires soon',  # not an expiry
    'keys rename phone phone!',                            # not a name
    'peer address',                                        # needs --lan or --tailscale
    'peer address --tailscale 192.168.1.20',               # a LAN address is not a Tailscale address
    'peer address --lan 100.101.102.103',                  # and the other way round
    'settings set reports.time 25:00',                     # not a time
    'settings set reports.time 8',                         # not HH:MM
    'settings set display.section-order claude,claude',    # each section once
    'settings set display.section-order claude,inbox',     # not a section
    'settings set notifications.cache-high maybe',         # not on or off
    'settings set display.nope on',                        # no such setting (exit 6)
    'settings get display',                                # no such setting (exit 6)
    'settings reset',                                      # an id or --page
    'settings reset display.theme --page display',         # not both
    'settings list --page everything',                     # not a page
    'access-log --listener web',                           # not a listener
    'access-log --limit 0',                                # above zero
    'history --weeks two',                                 # a number
    'history --weeks 2 --weeks 3',                         # once only
    'sessions --all=yes',                                  # a bare flag takes no value
    'keys list -a',                                        # options start with --
    'providers refresh everything',                        # not a provider
    'providers key set mistral',                           # not a provider
    'budgets set openrouter 12.505',                       # cents at most
    'budgets set openrouter',                              # needs an amount
    'reports show',                                        # needs a token
    'network require-key',                                 # needs on or off
    '--frob',                                              # options but no command
    'keys list --json=1',                                  # --json takes no value
    'peer address --tailscale',                            # --tailscale needs a value
    'keys create vz-k7mq2x-9tdr4h-a3wn8e-p5vc6j --scope dashboard',  # a name shaped like an access key
    'keys rename phone vz_k7mq2x_9tdr4h_a3wn8e_p5vc6j',    # the same key, spelled with underscores
    'keys create ' + PROVIDER_KEY_NAME + ' --scope dashboard',  # a name shaped like a provider key
    'history --weeks 9223372036854775808',                 # more than a 64-bit number holds
]
ACCEPTED_LINES = [
    'providers directory --json',
    'keys create phone --scope dashboard',
    'keys create raspberry-pi --scope dashboard --expires 90d',
    'keys create studio --scope peer --scope dashboard --expires 2026-12-31',
    'keys create pi --scope dashboard --expires 2026-12-31T08:00:00Z',
    'keys rename phone phone-old',
    'network dashboard tailscale on',
    'network dashboard lan OFF',
    'network require-key on',
    'peer address --tailscale 100.101.102.104',
    'peer address --lan 192.168.1.20 --tailscale 100.101.102.104',
    'peer address --lan ""',
    'peer address --tailscale fd7a:115c:a1e0::1',
    'settings set display.theme Standard',
    'settings set display.section-order claude,codex,overview',
    'settings set display.compact on',
    'settings set notifications.cache-velocity off',
    'settings set network.other-mac.lan-address 10.0.0.5',
    'settings set providers.glm-limits on --accept-disclosure',
    'settings reset --page notifications --yes',
    'settings reset display.theme',
    'settings list --page network --json',
    'access-log --listener dashboard --limit 20',
    'history --weeks 4',
    'reports list --page-size 20',
    'usage --grain day --from 2026-09-01 --to 2026-09-07 --source claude-code.transcript_usage.v1 --group model',
    'series --grain day --last 7 --group provider',
    'providers refresh',
    'providers refresh ALL',
    'budgets set openrouter 12.50',
    '--json keys list',
    'keys --help',
    'help keys',
    'network dashboard tailscale-require-key on',
    'network dashboard tailscale-require-key off',
    'settings set network.dashboard.tailscale-require-key on',
    'settings get network.dashboard.tailscale-require-key',
    'network dashboard --help',
    'peers',
    '--version',
    'sessions --all --other-mac',
    'sessions --all --other-machines',
    'network other-machines lan on',
    'network other-mac lan on',
    'network other-mac on',
    'keys create iphone15promax2024 --scope dashboard',   # digits in a name are fine
    'keys rename phone laptop-2026',
    'access-log --limit 9223372036854775807',
    'peer address --lan http://10.0.0.1',
    'peer address --tailscale http://[fd7a:115c:a1e0::1]:8078/',
    'settings set network.other-mac.lan-address HTTP://192.168.1.20:8078',
]
PLACEHOLDER_LINES = [
    'visualizer keys create <name> --scope peer',
    "visualizer peer address --tailscale <other machine's Tailscale IP>",
    """(umask 077 && set -C && visualizer keys create <other machine's name> --scope peer > "$HOME/visualizer-<other machine's name>-key.txt")""",
    'visualizer keys revoke <name> --yes',
    'visualizer settings set <id> <value>',
    'visualizer reports show <token>',
    'visualizer <command> --help',
]


CLI_BINARY_VARIABLE = 'VISUALIZER_CLI_BINARY'


def fresh_cli_build(environment=None):
    """The CLI build to check the docs against. `VISUALIZER_CLI_BINARY` names
    one explicitly (the fresh-snapshot gate points it at its own build), and
    then a missing file is a failure, never a reason to skip. Otherwise the
    checkout's debug build, when it is newer than every Swift source; else None."""
    named = (os.environ if environment is None else environment).get(CLI_BINARY_VARIABLE)
    if named:
        binary = Path(named)
        if not binary.is_file():
            raise AssertionError(f'{CLI_BINARY_VARIABLE} names no built CLI: {named}')
        return binary
    binary = ROOT / '.build' / 'debug' / 'visualizer-api'
    if not binary.is_file():
        return None
    built = binary.stat().st_mtime
    if any(path.stat().st_mtime > built for path in (ROOT / 'Sources').rglob('*.swift')):
        return None
    return binary


# ---------------------------------------------------------------------------
# Every doc this repository keeps, and the facts several of them must state
# the same way.

# Private notes that never enter the public export (the exporter drops them),
# so a check reads them only where they exist: in the full checkout.
PRIVATE_NOTES = {'CLAUDE.md', 'docs/FEATURE-NOTES.md'}


def present(docs):
    """`docs` without the private notes this tree does not hold. A public doc
    that is missing still fails the check that reads it."""
    return [doc for doc in docs if doc not in PRIVATE_NOTES or (ROOT / doc).is_file()]


def all_docs():
    """Every Markdown file the docs describe the product in, public or not."""
    docs = ['README.md', 'AGENTS.md', 'PRIVACY.md', 'USER_GUIDE.md', 'CLAUDE.md']
    return present(docs + sorted(path.relative_to(ROOT).as_posix() for path in (ROOT / 'docs').glob('*.md')))


def flat(text):
    """Text with every run of whitespace as one space (hard-wrapped docs)."""
    return re.sub(r'\s+', ' ', text)


def sections(text):
    """The text between one heading and the next, in order."""
    return re.split(r'(?m)^#{1,6} ', text)


# The private file an agent sends `keys create` into, as every doc and the
# tool's own hints spell it (a name or <placeholder>, scopes, an optional
# expiry), and the sentence that always goes with it.
PRIVATE_FILE = re.compile(
    r'\(umask 077 && set -C && visualizer keys create (?P<name>NAME|<[^<>]+>|[a-z0-9][a-z0-9._-]*)'
    r' --scope (?:SCOPE|<[^<>]+>|[a-z-]+)(?: --scope [a-z-]+)*(?: --expires [\w-]+)?(?P<yes> --yes)?'
    r' > "\$HOME/visualizer-(?P=name)-key\.txt"\)')
# `keys create` shares a secret, so it runs only with `--yes` (#192). The
# setup guides must use this form.
PRIVATE_FILE_TEMPLATE = '(umask 077 && set -C && visualizer keys create NAME --scope SCOPE --yes > "$HOME/visualizer-NAME-key.txt")'
DO_NOT_READ = ('The secret is printed once, into that file only. Do not print or read the file yourself: '
               'the person opens it, uses the key, then deletes it.')
HINTS_SWIFT = 'Sources/ClaudeVisualizerCore/AccessKeyHints.swift'
INTERPOLATION = '\0'


def swift_string_literals(source):
    """Each string literal in Swift `source`, in order, as (start, end, text):
    escapes decoded and every interpolation replaced by INTERPOLATION. Reads
    "…", raw #"…"# and multi-line \"\"\" literals; skips comments."""
    literals, index = [], 0
    escapes = {'n': '\n', 't': '\t', 'r': '\r', '0': '\0', '"': '"', "'": "'", '\\': '\\'}
    while index < len(source):
        if source.startswith('//', index):
            index = source.find('\n', index)
            index = len(source) if index < 0 else index
            continue
        if source.startswith('/*', index):
            end = source.find('*/', index + 2)
            index = len(source) if end < 0 else end + 2
            continue
        quote = re.match(r'(#*)("""|")', source[index:])
        if not quote:
            index += 1
            continue
        start, pounds, multiline = index, quote.group(1), quote.group(2) == '"""'
        close, escape = quote.group(2) + pounds, '\\' + pounds
        cursor, text = index + len(quote.group(0)), []
        while cursor < len(source) and not source.startswith(close, cursor):
            if source.startswith(escape, cursor):
                cursor += len(escape)
                char = source[cursor]
                if char == '(':
                    depth, cursor = 1, cursor + 1
                    while depth:
                        depth += {'(': 1, ')': -1}.get(source[cursor], 0)
                        cursor += 1
                    text.append(INTERPOLATION)
                    continue
                if char == 'u':
                    end = source.index('}', cursor)
                    text.append(chr(int(source[cursor + 2:end], 16)))
                    cursor = end + 1
                    continue
                if char == '\n' and multiline:
                    cursor += 1
                    continue
                text.append(escapes.get(char, char))
                cursor += 1
                continue
            text.append(source[cursor])
            cursor += 1
        value = ''.join(text)
        if multiline:
            lines = value.split('\n')[1:]
            indent = re.match(r'[ \t]*', lines[-1]).group(0) if lines else ''
            value = '\n'.join(line[len(indent):] if line.startswith(indent) else line for line in lines[:-1])
        literals.append((start, cursor + len(close), value))
        index = cursor + len(close)
    return literals


def swift_texts(source):
    """The strings a Swift file builds from literals, with literals joined by
    `+` read as one text."""
    texts, previous = [], None
    for start, end, value in swift_string_literals(source):
        if previous is not None and re.fullmatch(r'\s*\+\s*', source[previous:start]):
            texts[-1] += value
        else:
            texts.append(value)
        previous = end
    return texts


def template_shape(text):
    """A private-file command with its name and scope blanked."""
    return re.sub(r'\bNAME\b|\bSCOPE\b|' + INTERPOLATION, '•', text)


def hint_problems(source):
    """Where a Swift hint helper's private-file command or do-not-read
    sentence differs from the docs' (`PRIVATE_FILE_TEMPLATE`, `DO_NOT_READ`)."""
    texts = swift_texts(source)
    problems = []
    commands = [command for text in texts for command in re.findall(r'\(umask 077[^()]*\)', text)]
    if not commands:
        problems.append('no private-file command')
    for command in commands:
        if template_shape(command) != template_shape(PRIVATE_FILE_TEMPLATE):
            problems.append(f'command differs: {command!r}')
    def split(text):
        return re.split(r'(?<=[.!?)])\s+(?=[A-Z(])', flat(text).strip())

    sentences = [sentence for text in texts for sentence in split(text)
                 if 'printed once' in sentence or 'Do not print or read' in sentence]
    if not any('Do not print or read' in sentence for sentence in sentences):
        problems.append('no do-not-read sentence')
    for sentence in sentences:
        if sentence not in split(DO_NOT_READ):
            problems.append(f'sentence differs: {sentence!r}')
    return problems


# Where the app, the control socket and the tool make their failure codes.
ERROR_CODE_SWIFT = (['Sources/ClaudeVisualizerCore/AppControlRules.swift',
                     'Sources/ClaudeVisualizerCore/SettingsCatalog.swift',
                     'Sources/ClaudeVisualizerCore/AccessKeys.swift']
                    + ['Sources/ClaudeVisualizerCore/' + name for name in
                       ('Control*.swift', 'VisualizerCLI*.swift')]
                    + ['visualizer/visualizer/ClaudeVisualizer/Services/AppControl*.swift'])
EXIT_BY_KIND = {'failed': 1, 'usage': 2, 'unavailable': 3, 'refused': 4, 'notFound': 6}


def control_error_codes():
    """{code: set of exits} for every failure code a router, the control
    socket or the tool can answer with. An empty set: the exit is chosen at
    run time (a read-only query's HTTP status)."""
    paths = sorted({path for pattern in ERROR_CODE_SWIFT for path in ROOT.glob(pattern)})
    protocol = read('Sources/ClaudeVisualizerCore/ControlProtocol.swift')
    client = protocol[protocol.index('public enum ControlClientError'):]
    client = dict(re.findall(r'static let (\w+) = "([a-z_]+)"', client[:client.index('\n}\n')]))
    keys = read(KEYS_SWIFT)
    key_codes = keys[keys.index('public var code: String {'):]
    key_codes = dict(re.findall(r'case \.(\w+): return "([a-z_]+)"', key_codes[:key_codes.index('public var message')]))
    mapping = protocol[protocol.index('public static func from(_ error: AccessKeyError)'):]
    mapping = mapping[:mapping.index('\n    }\n')]
    codes = {}

    def add(code, exit_code):
        codes.setdefault(code, set()).update([] if exit_code is None else [exit_code])

    for cases, kind in re.findall(r'case ((?:\.\w+(?:, )?)+): return \.(\w+)\(error\.code', mapping):
        for case in re.findall(r'\.(\w+)', cases):
            add(key_codes[case], EXIT_BY_KIND[kind])
    assert len(codes) == len(key_codes), 'every key-store error maps to an exit'
    for path in paths:
        source = path.read_text()
        call = r'(?<![\w])\.?(usage|refused|notFound|unavailable|failed|withoutEcho)\(\s*'
        for kind, code in re.findall(call + r'"([a-z][a-z0-9_]*)"', source):
            add(code, EXIT_BY_KIND.get(kind, 2))
        for kind, name in re.findall(call + r'ControlClientError\.(\w+)', source):
            add(client[name], EXIT_BY_KIND.get(kind, 2))
        for code, kind in re.findall(r'ControlFailure\(\s*code:\s*"([a-z_]+)"[^)]*?exit:\s*\.(\w+)', source, re.S):
            add(code, EXIT_BY_KIND[kind])
        for code, exit_code in re.findall(r'"code":"([a-z_]+)","exit":(\d)', source):
            add(code, int(exit_code))
        for code in re.findall(r'\bcode\b[^\n"]*\?\?\s*"([a-z_]+)"', source):
            add(code, None)
    return codes


def documented_fields(row):
    """The top-level field names of a result-shape row in docs/CLI.md: the
    backticked names outside every {…}, […] and (…)."""
    cell = row.split('|')[2]
    depth, top, current = 0, [], None
    for char in cell:
        if char in '{[(':
            depth += 1
        elif char in '}])':
            depth -= 1
        elif char == '`' and depth == 0:
            if current is None:
                current = ''
            else:
                top.append(current)
                current = None
        elif current is not None:
            current += char
    return {name for name in top if name != 'null'}


def swift_result_fields(name):
    """The top-level keys a result type in VisualizerCLIResults.swift reads
    back in `init?(json:)` (the round trip every result is tested with)."""
    results = read('Sources/ClaudeVisualizerCore/VisualizerCLIResults.swift')
    body = results[results.index(f'public struct {name}'):]
    body = body[:body.index('\n}\n')]
    body = body[body.index('public init?(json: [String: Any])'):]
    return set(re.findall(r'\bf\.\w+\(\s*"(\w+)"', body))


RESULTS_SWIFT = 'Sources/ClaudeVisualizerCore/VisualizerCLIResults.swift'

# The `CLIFields` readers that take an object or a list of objects. A result
# shape in docs/CLI.md gives such a field's shape ({…}, […] or "(one … row)"),
# so an agent never reads an object as a name or an id.
OBJECT_READERS = {'object', 'optionalObject', 'objects', 'optionalObjects', 'rawObject'}


def swift_object_fields(name):
    """{field: row type, or None for a plain object} for every field the
    result type `name` reads back as an object or a list of objects."""
    results = read(RESULTS_SWIFT)
    match = re.search(rf'public struct {name}\b', results)
    assert match, f'{RESULTS_SWIFT} has no public struct {name}'
    body = results[match.start():]
    body = body[:body.index('\n}\n')]
    body = body[body.index('public init?(json: [String: Any])'):]
    return {field: row or None for reader, field, row in re.findall(
        r'\bf\.(\w+)\(\s*"(\w+)"(?:\s*,\s*(\w+)\.init\(json:\))?', body) if reader in OBJECT_READERS}


def documented_shape(row, field):
    """The text right after `field` in a result-shape row: its {…}, […] or
    (…) shape, or '' when the row gives none."""
    cell = row.split('|')[2]
    depth, index, end = 0, 0, None
    while index < len(cell) and end is None:
        char = cell[index]
        if char == '`':
            close = cell.index('`', index + 1)
            if depth == 0 and cell[index + 1:close] == field:
                end = close + 1
            index = close + 1
            continue
        depth += {'[': 1, '{': 1, '(': 1, ']': -1, '}': -1, ')': -1}.get(char, 0)
        index += 1
    assert end is not None, f'`{field}` is not a top-level field of: {row[:60]}'
    rest = cell[end:].lstrip()
    if rest[:1] not in ('{', '[', '('):
        return ''
    depth, index = 0, 0
    while True:
        depth += {'[': 1, '{': 1, '(': 1, ']': -1, '}': -1, ')': -1}.get(rest[index], 0)
        index += 1
        if depth == 0:
            return rest[:index]


def documented_inner_fields(row, field):
    """The field names a result-shape row gives inside `field`'s {…} or
    [{…}] shape."""
    shape = documented_shape(row, field)
    assert shape[:1] in ('{', '['), f'`{field}` has no {{…}} or [{{…}}] shape in: {row[:60]}'
    inner = shape.strip('[]').strip().strip('{}')
    return documented_fields('| x |' + inner + '|')


# docs/CLI.md's result-shape rows and the Swift type each one describes. The
# `usage`/`series`/`pricing`/`reports` row passes the read-only query
# service's own document through and has no type of its own.
RESULT_ROWS = {
    '| `status` |': 'StatusResult', '| `sessions` |': 'SessionsResult', '| `limits` |': 'LimitsResult',
    '| `balances` |': 'BalancesResult', '| `history` |': 'HistoryResult', '| `peer status` |': 'PeerStatus',
    '| `peer address` |': 'PeerAddressResult', '| `peer key set`, `peer key remove` |': 'PeerKeyResult',
    '| `access-log` |': 'AccessLogResult', '| `access-log clear` |': 'AccessLogClearResult',
    '| `blob-world` |': 'BlobWorldStatus', '| `settings list` |': 'SettingsListResult',
    '| `settings get` |': 'SettingResult', '| `settings set` and every network shortcut |': 'SettingChangeResult',
    '| `settings reset` |': 'SettingsResetResult', '| `network status` |': 'NetworkStatusResult',
    '| `keys list` |': 'KeysResult', '| `keys create` |': 'KeyCreatedResult',
    '| `keys revoke`, `keys rename` |': 'KeyChangeResult', '| `providers list`, `providers refresh` |': 'ProvidersResult',
    '| `providers directory` |': 'ProviderDirectoryResult',
    '| `providers key set`, `providers key remove` |': 'ProviderChangeResult', '| `budgets list` |': 'BudgetsResult',
    '| `budgets set`, `budgets remove` |': 'BudgetChangeResult', '| `names list` |': 'NamesResult',
    '| `names set`, `names remove` |': 'NameChangeResult',
    '| `names models` |': 'ModelNamesResult', '| `names models set`, `names models remove` |': 'ModelNameChangeResult',
    '| `peer key retry` |': 'PeerKeyRetryResult', '| `display reset` |': 'DisplayResetResult',
    '| `dashboard open` |': 'DashboardOpenResult',
    '| `peer machines`, `peer machines add`, `peer machines set`, `peer machines remove` |': 'PeerMachinesResult', '| `backups list` |': 'BackupsResult',
    '| `backups create` |': 'BackupSavedResult', '| `backups import` |': 'BackupImportResult',
    '| `backups restore` |': 'BackupRestoreResult', '| `history clear` |': 'HistoryClearResult',
    '| `history recheck` |': 'HistoryRecheckResult',
    '| `launch` |': 'LaunchResult', '| `quit` |': 'QuitResult', '| `doctor` |': 'DoctorResult',
    '| `version` |': 'VersionResult',
}
DOCUMENT_ROW = '| `usage`, `series`, `pricing`, `reports list`, `reports show` |'

# The dashboard Overview in `status` (wave 6): its alerts and recent events.
# The docs may describe them before the Swift change that adds them lands, but
# only while StatusResult has neither field. Once either exists, both are
# checked like every other field, and any disagreement fails.
OVERVIEW_ROWS = {'alerts': {'severity', 'project', 'provider', 'message'},
                 'recentEvents': {'time', 'kind', 'provider', 'project', 'message'}}


def overview_pending():
    """Always False now that StatusResult carries both fields; kept so a
    future removal of either field fails loudly instead of being skipped."""
    fields = swift_result_fields('StatusResult')
    if not set(OVERVIEW_ROWS) <= fields:
        raise AssertionError('StatusResult must carry alerts and recentEvents')
    return False


def prose(text):
    """`flat` text without Markdown's code and bold marks."""
    return flat(text).replace('`', '').replace('**', '')


# The Blob World exemption, worded the same everywhere it is explained.
BLOB_WORLD_EXEMPT = ('Blob World is exempt: while it is on, 127.0.0.1:7777 serves the same session state as the '
                     'Other machines listener to any program on this Mac, with no key, plus the other machine\'s sessions while '
                     'Other machines\' blobs is on. Turn Blob World off if Require a key from this Mac too must keep that '
                     'state closed.')
BLOB_WORLD_EXEMPT_BEFORE_138 = ('Blob World is exempt: while it is on, 127.0.0.1:7777 serves the same session state as the '
                                'Other Mac listener to any program on this Mac, with no key, plus the other Mac\'s sessions '
                                'while Other Mac\'s blobs is on. Turn Blob World off if Require a key from this Mac too must '
                                'keep that state closed.')



class PublicDocumentationTests(unittest.TestCase):
    def test_remote_session_details_explain_disclosure_and_shown_history(self):
        guide = read('docs/OTHER-MACHINES.md')
        for term in ['**Agents**', '**Tools**', 'start closed', 'independent',
                     '**shown**', 'not a lifetime total', 'inactive agent history',
                     'model', 'tokens', 'tool-call counts', 'not recorded']:
            self.assertIn(term, guide)
        self.assertIn('Agents/Tools', read('docs/CAPABILITY-MATRIX.md'))

    def test_claude_subprocess_children_grouping_and_fallback_are_documented(self):
        # The name the docs give is the one the Mac and the collector use.
        self.assertIn('"Headless agent \\(', read('Sources/ClaudeVisualizerCore/SubprocessChildRules.swift'))
        guide = read('docs/USER_GUIDE.md')
        section = guide[guide.index('### Claude Code sessions started by another session'):]
        section = section[:section.index('\n### ', 1)]
        for term in ['subprocess', "under that session's row", '**Headless agent N**',
                     "usage counts in the parent's totals", 'no longer a top-level row',
                     'no Claude Code row or count', 'no recent event', 'no notification',
                     'When the parent is not listed', 'stays a normal session row',
                     'the folder it runs in never decides', 'Linux machine']:
            self.assertIn(term, section)
        matrix = read('docs/CAPABILITY-MATRIX.md')
        row = next(line for line in matrix.splitlines()
                   if line.startswith('| Context, activity, child sessions and costs |'))
        for term in ['subprocess', "under that parent's row", 'Headless agent',
                     "usage in the parent's totals", 'no top-level row', 'Claude Code count',
                     'When the parent is not listed', 'stays a normal row', 'never the folder',
                     'Linux collector']:
            self.assertIn(term, row)

    def test_weekly_detail_scope_is_distinct_from_linked_mac_reports(self):
        guide = read('docs/USAGE-REPORTS.md')
        for term in ['**This Mac only**', 'this Mac', 'not a combined total',
                     'zero here does not establish zero use on another Mac',
                     '**Usage reports**', 'machine breakdown']:
            self.assertIn(term, guide)
        self.assertIn('This Mac only', read('docs/CAPABILITY-MATRIX.md'))
        self.assertIn('unknown collection/Other machines coverage', read('docs/CAPABILITY-MATRIX.md'))

    def test_private_report_labels_do_not_change_report_identity(self):
        guide = read('docs/USAGE-REPORTS.md')
        for term in ['Other Mac profile', 'Other Mac project', 'peer.share-names',
                     'never display a digest suffix', 'assigned project', 'no project', 'grouping', 'filtering',
                     'pseudonyms', 'do not reveal', 'tooltip', 'Ordinary names and malformed tokens']:
            self.assertIn(term, guide)
        self.assertIn('compact private labels', read('docs/CAPABILITY-MATRIX.md'))

    def test_tailscale_dashboard_key_requirement_is_documented(self):
        setting = 'network.dashboard.tailscale-require-key'
        self.assertEqual(setting_specs()[setting], ('bool', ['on', 'off']))
        for command in ['network dashboard tailscale-require-key on',
                        'settings set network.dashboard.tailscale-require-key off']:
            self.assertIsNone(invocation_problem(command.split(), command_table(), setting_specs()))
        for doc in ['README.md', 'docs/USER_GUIDE.md', 'docs/CLI.md']:
            text = read(doc)
            self.assertIn('Require approved device/key on Tailscale', text, doc)
        self.assertIn('`keyless`', read('docs/CLI.md'))
        self.assertIn('Tailscale/keyless', read('docs/USER_GUIDE.md'))

    def test_local_links_resolve_and_are_exported(self):
        paths = exports()
        count = 0
        for doc in public_docs():
            for target in re.findall(r'\]\(([^)]+)\)', read(doc)):
                parsed = urlsplit(target.strip('<>'))
                if parsed.scheme or parsed.netloc:
                    continue
                path = (ROOT / doc).parent / unquote(parsed.path) if parsed.path else ROOT / doc
                path = path.resolve()
                with self.subTest(doc=doc, target=target):
                    self.assertTrue(path.is_file(), f'Missing link: {path}')
                    rel = path.relative_to(ROOT).as_posix()
                    self.assertTrue(any(rel == p or rel.startswith(p + '/') for p in paths),
                                    f'Link will be absent from public export: {rel}')
                    if parsed.fragment and path.suffix == '.md':
                        self.assertIn(unquote(parsed.fragment), anchors(path.read_text()))
                count += 1
        self.assertGreater(count, 60)

    def test_public_setup_guides_ship_without_private_session_notes(self):
        paths = exports()
        for path in ['AGENTS.md', 'docs/USER_GUIDE.md', 'docs/CLI.md', 'docs/AGENT-SETUP.md',
                     'scripts/tests/test_public_docs.py']:
            self.assertIn(path, paths)
        self.assertIn('docs/RELEASE-NOTES-1.3.27.md', paths)
        # Unreleased drafts and private notes do not enter the public export.
        for path in ['CLAUDE.md', 'IDEAS.md', 'SESSION.md', 'flags.md', 'docs/FEATURE-NOTES.md',
                     'docs/RELEASE-NOTES-NEXT.md']:
            self.assertNotIn(path, paths)
        exporter = read('scripts/export_public_snapshot.py')
        self.assertIn('from source_links import', exporter)
        self.assertIn('private_path(name)', exporter)
        policy = read('scripts/source_links.py')
        match = re.search(r'PRIVATE_FILES = \{(.*?)\}', policy, re.S)
        if match is None:
            self.fail("The shared export policy must declare its private filenames")
        forbidden = set(re.findall(r"'([^']+)'", match.group(1)))
        self.assertNotIn('AGENTS.md', forbidden)
        self.assertIn('CLAUDE.md', forbidden)
        self.assertIn('scripts.tests.test_public_docs', read('scripts/verify_fresh_snapshot.sh'))

    def test_phone_setup_covers_both_routes_and_access_controls(self):
        guide = read('docs/USER_GUIDE.md')
        for term in ['Local network (Wi-Fi/LAN)', 'Tailscale', 'Access key', 'Create a key first',
                     'visualizer keys create phone --scope dashboard', 'Require a key from this Mac too',
                     'legacy-dashboard-token', 'legacy-shared-token',
                     '/login', 'Access log', 'unencrypted', '8077', '127.0.0.1']:
            self.assertIn(term, guide)
        # The sign-in page asks for an "Access key" now; the old "Access token"
        # wording may only describe the older version and its migration.
        for line in guide.splitlines():
            if 'Access token' in line:
                self.assertIn('1.3.26', line, line)
        for doc in public_docs():
            text = read(doc)
            for stale in ['separate Python service', 'Standard screenshot pending',
                          'pending migration to', 'schema 3']:
                self.assertNotIn(stale, text, doc)

    def test_readme_shows_both_themes_and_explains_controls(self):
        readme = read('README.md')
        looks = next(part for part in sections(readme) if part.startswith('Two looks'))
        self.assertIn('**Retro CRT** is the default', looks)
        self.assertIn('one switch away', looks)
        self.assertIn('**Settings → Appearance → Theme**', looks)
        self.assertIn('Web dashboard previews with synthetic data', looks)
        for theme in ['retro', 'standard-dark']:
            image = f'Tests/Fixtures/dashboard-screenshots/{theme}-desktop.png'
            self.assertIn(f']({image})', looks)
            self.assertTrue((ROOT / image).is_file())
        for layout in ['By provider', 'Limits on top', 'compact']:
            self.assertIn(layout, looks)
        cli = next(part for part in sections(readme) if part.startswith('Use it from the command line'))
        self.assertIn('The optional web dashboard and Other machines have read-only HTTP routes', cli)
        self.assertIn('the old standalone HTTP agent API is retired', cli)
        self.assertIn('rendered dashboards and Blob World scene stay in the UI', cli)
        # The documentation follows the shipping default, not a proposed theme.
        # The theme is the vendored suite kit (Sources/TicToolsTheme).
        views = 'visualizer/visualizer/ClaudeVisualizer/Views/'
        kit = read('Sources/TicToolsTheme/VisualTheme.swift')
        self.assertIn('public static let defaultTheme: VisualTheme = .retro', kit)
        self.assertIn('static let defaultValue: VisualTheme = .defaultTheme', kit)
        self.assertIn('visualTheme: VisualTheme = .defaultTheme', read(views + 'DetailWindowView.swift'))
        for view in ['SessionListView.swift', 'DetailWindowView.swift']:
            self.assertIn('.themeRoot(brand: .visualizer', read(views + view))
        self.assertIn('AppearanceSettingsSection {', read(views + 'DisplaySettingsView.swift'))

    def test_readme_points_people_and_agents_at_the_command_line(self):
        readme = read('README.md')
        for term in ['docs/CLI.md', 'docs/AGENT-SETUP.md', 'visualizer keys create phone --scope dashboard --yes',
                     'Require a key from this Mac too', 'Create a key first', 'do not bypass Gatekeeper',
                     'Always Allow', 'Local network', 'incoming network connections']:
            self.assertIn(term, readme)

    def test_packaged_first_open_keeps_gatekeeper_and_release_source_is_clean(self):
        package = read('scripts/package-dmg.sh')
        self.assertIn('Open Anyway', package)
        self.assertIn('right-click -> Open', package)
        self.assertNotIn('com.apple.quarantine', package)
        release = read('scripts/build-release.sh')
        self.assertIn('status --porcelain --untracked-files=all', release)
        self.assertIn('clean committed tree', release)
        self.assertLess(release.index('status --porcelain --untracked-files=all'), release.index('xcodebuild '))

    def test_no_doc_runs_the_retired_visualizer_api_commands(self):
        """#192 retired the read-only HTTP API and the `visualizer-api` read
        commands that asked it. The bundled file keeps that name, but no
        current doc tells anyone to run `visualizer-api <command>` or to ask
        port 8079; release notes keep their history."""
        for doc in public_docs():
            if Path(doc).name.startswith('RELEASE-NOTES-'):
                continue
            for line in read(doc).splitlines():
                with self.subTest(doc=doc, line=line.strip()[:80]):
                    self.assertIsNone(re.match(r'\s*(?:~/.local/bin/|\.build/debug/)?visualizer-api \w', line), doc)
                    self.assertNotIn('127.0.0.1:8079/', line, doc)
        self.assertFalse((ROOT / 'docs/READ-ONLY-API.md').exists())
        self.assertFalse((ROOT / 'Sources/ClaudeVisualizerCore/ReadOnlyCLI.swift').exists())

    def test_visualizer_examples_name_real_commands(self):
        """Every `visualizer …` line in a shell block of a public doc would be
        accepted by the CLI's parser: real words, real options for that
        command, allowed values, required options, valid setting values."""
        table, settings = command_table(), setting_specs()
        self.assertGreater(len(table), 50, 'the Swift command table was not parsed')
        sources = read('Sources/ClaudeVisualizerCore/CLILedgerIngestion.swift')
        count = 0
        for doc in public_docs():
            for line in shell_lines(read(doc)):
                for arguments in visualizer_invocations(line):
                    count += 1
                    with self.subTest(doc=doc, line=line):
                        problem = invocation_problem(arguments, table, settings)
                        self.assertIsNone(problem, f'{doc}: {problem}: {line}')
                        if '--source' in arguments:
                            value = arguments[arguments.index('--source') + 1]
                            self.assertIn('"' + value + '"', sources, f'{doc}: {line}')
        self.assertGreaterEqual(count, 40)

    def test_invocation_check_refuses_what_the_cli_refuses(self):
        """The docs check above is only as good as its copy of the parser:
        each refused line breaks a different rule the real CLI enforces."""
        table, settings = command_table(), setting_specs()
        for line in REFUSED_LINES:
            with self.subTest(line=line):
                self.assertIsNotNone(invocation_problem(shlex.split(line), table, settings),
                                     f'the docs check accepts a line the CLI refuses: visualizer {line}')
        for line in ACCEPTED_LINES:
            with self.subTest(line=line):
                self.assertIsNone(invocation_problem(shlex.split(line), table, settings), f'visualizer {line}')
        for line in PLACEHOLDER_LINES:
            with self.subTest(line=line):
                invocations = list(visualizer_invocations(line))
                self.assertEqual(len(invocations), 1, line)
                self.assertIsNone(invocation_problem(invocations[0], table, settings), line)
        # Quotes, redirects, subshells and comments are read the way the shell reads them.
        self.assertEqual(list(visualizer_invocations(
            '(umask 077 && set -C && visualizer keys create phone --scope dashboard --yes > "$HOME/visualizer-phone-key.txt")')),
            [['keys', 'create', 'phone', '--scope', 'dashboard', '--yes']])
        self.assertEqual(list(visualizer_invocations('visualizer peer address --lan ""  # clears it')),
                         [['peer', 'address', '--lan', '']])
        self.assertEqual(list(visualizer_invocations('pbpaste | visualizer peer key set')), [['peer', 'key', 'set']])

    def test_invocation_check_matches_the_built_cli(self):
        """With a fresh debug build, the real parser agrees with this file's
        copy: the same command table, the same settings, and the same verdict
        on every sample line. The CLI is pointed at a socket that does not
        exist, so an accepted line ends in `not_running` and nothing reaches a
        running app."""
        binary = fresh_cli_build()
        if binary is None:
            self.skipTest('no debug build of the CLI newer than the Swift sources')
        work = Path(tempfile.mkdtemp(prefix='vz-docs-cli-'))
        self.addCleanup(shutil.rmtree, work, True)
        (work / 'visualizer').symlink_to(binary)
        environment = dict(os.environ, VISUALIZER_CONTROL_SOCKET=str(work / 'control.sock'))
        environment.pop('VISUALIZER_API_KEY', None)

        def run(arguments):
            # `--json` goes first: last, it would be the value of a trailing option.
            completed = subprocess.run([str(work / 'visualizer'), '--json'] + arguments, env=environment,
                                       stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
            return completed.returncode, json.loads(completed.stdout)

        code, envelope = run(['commands'])
        self.assertEqual(code, 0, envelope)
        real = []
        for command in envelope['result']['commands']:
            real.append({'id': command['id'], 'words': command['words'], 'aliases': command['aliases'],
                         'fixed': command['fixedArgs'],
                         'arguments': [{'name': a['name'], 'required': a['required'], 'choices': a.get('choices')}
                                       for a in command['arguments']],
                         'options': [{'name': o['name'], 'valued': o['takesValue'], 'repeatable': o['repeatable'],
                                      'choices': o.get('choices'),
                                      # Only an aliased option has the key (#138); the table side defaults to [].
                                      'aliases': o.get('aliases', [])} for o in command['options']]})
        self.assertEqual(command_table(), real)

        code, envelope = run(['settings', 'list'])
        self.assertEqual(code, 3, envelope)
        real_settings = {}
        for row in envelope['result']['settings']:
            kind = row['type']
            if kind == 'ip-address':
                kind = 'tailscale' if 'tailscale' in row['id'] else 'lan'
            real_settings[row['id']] = (kind, row.get('allowed'))
        self.assertEqual(setting_specs(), real_settings)

        table, settings = command_table(), setting_specs()
        for line in REFUSED_LINES + ACCEPTED_LINES:
            arguments = shlex.split(line)
            with self.subTest(line=line):
                code, envelope = run(arguments)
                refused = code in (2, 6)
                self.assertFalse(refused and code == 6 and envelope['error']['code'] != 'unknown_setting', envelope)
                self.assertEqual(invocation_problem(arguments, table, settings) is not None, refused,
                                 f'visualizer {line} -> exit {code}: {envelope.get("error")}')

    def test_secret_and_access_commands_in_docs_carry_yes(self):
        """#192: a command that shares a secret or grants access runs only
        with `--yes`, so every documented example of one carries it (shell
        blocks and inline code alike). Release notes keep their history."""
        table = command_table()
        rules = read('Sources/ClaudeVisualizerCore/AppControlRules.swift')
        marker = 'accessOpeningSettings: [String: Bool] = ['
        block = rules[rules.index(marker) + len(marker):]
        block = block[:block.index(']')]
        opening = {key: value == 'true' for key, value in re.findall(r'"([\w.-]+)": (true|false)', block)}
        self.assertIn('network.dashboard.lan', opening)
        self.assertIs(opening['network.require-key-on-this-mac'], False)
        commands = read(COMMANDS_SWIFT)
        calls = re.split(r'(?=CLICommandSpec\(")', commands)
        sharing = {re.match(r'CLICommandSpec\("([\w.-]+)"', call).group(1)
                   for call in calls if call.startswith('CLICommandSpec("') and 'sharesSecret: true' in call}
        self.assertEqual(sharing, {'keys.create', 'peer.key.set', 'providers.key.set'})
        spellings = [(tuple(spelling), entry) for entry in table for spelling in [entry['words']] + entry['aliases']]

        def needs_yes(arguments):
            words = [word for word in arguments if not word.startswith('-')]
            best = None
            for spelling, entry in spellings:
                if tuple(words[:len(spelling)]) == spelling and len(spelling) > (best[0] if best else 0):
                    best = (len(spelling), entry)
            if not best:
                return False
            length, entry = best
            if entry['id'] in sharing:
                return True
            rest = words[length:]
            setting, value = entry['fixed'].get('id'), entry['fixed'].get('value')
            if entry['id'] == 'settings.set' and len(rest) >= 2:
                setting, value = rest[0], rest[1]
            elif value is None and rest:
                value = rest[0]
            if setting not in opening or value is None:
                return False
            turned = {'on': True, 'yes': True, 'true': True, 'off': False, 'no': False, 'false': False}.get(value.lower())
            return turned is not None and turned == opening[setting]

        self.assertTrue(needs_yes(['network', 'dashboard', 'lan', 'on']))
        self.assertTrue(needs_yes(['peer', 'on']))
        self.assertTrue(needs_yes(['network', 'require-key', 'off']))
        self.assertFalse(needs_yes(['network', 'require-key', 'on']))
        self.assertFalse(needs_yes(['network', 'dashboard', 'off']))
        count = 0
        for doc in public_docs():
            if Path(doc).name.startswith('RELEASE-NOTES-'):
                continue
            text = read(doc)
            # Shell blocks, and inline code that is a whole command line (a
            # bare `visualizer keys create` names the command; it is not one).
            # (Table rows spell alternatives as `a\\|b`; those are references.)
            lines = list(shell_lines(text)) + [span for span in re.findall(r'`(visualizer [^`]+|\(umask 077[^`]+)`', text)
                                               if '\\|' not in span]
            for line in lines:
                for arguments in visualizer_invocations(line):
                    if not needs_yes(arguments) or any(tuple(arguments) == spelling for spelling, _ in spellings):
                        continue
                    count += 1
                    with self.subTest(doc=doc, line=line.strip()[:100]):
                        self.assertIn('--yes', arguments, f'{doc}: {line.strip()}')
        self.assertGreaterEqual(count, 10)

    def test_named_cli_build_is_used_or_fails(self):
        """`VISUALIZER_CLI_BINARY` makes the cross-check above run against that
        build; when it names no file, the docs test fails instead of skipping.
        The fresh-snapshot gate sets it after its own build, so the release
        gate always runs the cross-check."""
        work = Path(tempfile.mkdtemp(prefix='vz-docs-cli-'))
        self.addCleanup(shutil.rmtree, work, True)
        built = work / 'visualizer-api'
        built.write_text('')
        self.assertEqual(fresh_cli_build({CLI_BINARY_VARIABLE: str(built)}), built)
        with self.assertRaises(AssertionError):
            fresh_cli_build({CLI_BINARY_VARIABLE: str(work / 'missing' / 'visualizer-api')})
        with self.assertRaises(AssertionError):
            fresh_cli_build({CLI_BINARY_VARIABLE: str(work)})
        gate = read('scripts/verify_fresh_snapshot.sh')
        build = gate.index('swift build --disable-sandbox --scratch-path "$SCRATCH"')
        rerun = gate.index(f'{CLI_BINARY_VARIABLE}="$SCRATCH/debug/visualizer-api" python3 -m unittest '
                           'scripts.tests.test_public_docs')
        self.assertGreater(rerun, build, 'the gate must re-run the docs test after its swift build')
        self.assertIn('check env ' + CLI_BINARY_VARIABLE, gate[build:rerun + len(CLI_BINARY_VARIABLE)])

    def test_documented_setting_ids_exist(self):
        ids = setting_ids()
        self.assertGreaterEqual(len(ids), 50, 'the Swift settings catalogue was not parsed')
        count = 0
        for doc in public_docs():
            for setting in re.findall(r'settings (?:set|get|reset) ([a-z][\w-]*\.[\w.-]*)', read(doc)):
                setting = setting.rstrip('.')
                with self.subTest(doc=doc, setting=setting):
                    self.assertIn(setting, ids, f'{doc} names an unknown setting')
                count += 1
        self.assertGreaterEqual(count, 10)

    def test_cli_reference_is_complete(self):
        reference = read('docs/CLI.md')
        for command in command_table():
            self.assertIn('visualizer ' + ' '.join(command['words']), reference, 'docs/CLI.md must document this command')
        for code in range(7):
            self.assertRegex(reference, rf'(?m)^\| {code} \|', f'docs/CLI.md must explain exit code {code}')
        for setting in setting_ids():
            self.assertIn(f'`{setting}`', reference, 'docs/CLI.md must list every setting id')
        client_codes = read('Sources/ClaudeVisualizerCore/ControlProtocol.swift')
        client_codes = client_codes[client_codes.index('public enum ControlClientError'):]
        client_codes = client_codes[:client_codes.index('\n}\n')]
        key_codes = read('Sources/ClaudeVisualizerCore/AccessKeys.swift')
        key_codes = key_codes[key_codes.index('public var code: String {'):]
        key_codes = key_codes[:key_codes.index('public var message: String')]
        closed = read('Sources/ClaudeVisualizerCore/VisualizerCLIResults.swift')
        closed = re.search(r'static let closedReasons = \[(.*?)\]', closed).group(1)
        codes = (set(re.findall(r'static let \w+ = "([a-z_]+)"', client_codes))
                 | set(re.findall(r'return "([a-z_]+)"', key_codes)) | set(_quoted(closed)))
        self.assertGreaterEqual(len(codes), 20)
        for code in codes:
            self.assertIn(f'`{code}`', reference, 'docs/CLI.md must list every error and closed-reason code')
        for term in ['VISUALIZER_CONTROL_SOCKET', 'visualizer-cli/1',
                     'legacy-shared-token', 'legacy-dashboard-token', 'Require a key from this Mac too']:
            self.assertIn(term, reference)

    def test_cli_identity_privacy_and_timeout_contract(self):
        reference = read('docs/CLI.md')
        fields = swift_result_fields('AppInfo')
        self.assertEqual(fields, {'version', 'build', 'bundleIdentifier'})
        for command in ('status', 'version'):
            row = next(line for line in reference.splitlines() if line.startswith(f'| `{command}` |'))
            for field in fields:
                self.assertIn(f'`{field}`', row)
            self.assertNotIn('`bundlePath`', row)
        for phrase in ('outcome unknown', 'cancelled before dispatch', 'home-relative',
                       'never an absolute path', 'do not blindly retry'):
            self.assertIn(phrase, reference)

    def test_cli_reference_describes_retries_and_partial_answers(self):
        """What an agent branches on, checked against the Swift result types:
        a repeated `keys revoke` says so in `changed`/`note`, `status` keeps
        the reason sessions are missing in its own field, `backups restore
        --id` only guards the newest backup, secret-shaped names are refused,
        and the passed-through documents' units are spelled out."""
        reference = read('docs/CLI.md')
        lines = reference.splitlines()

        def row(prefix):
            return next(line for line in lines if line.startswith(prefix))

        results = read('Sources/ClaudeVisualizerCore/VisualizerCLIResults.swift')

        def struct(name):
            body = results[results.index(f'public struct {name}'):]
            return body[:body.index('\n}\n')]

        key_change = struct('KeyChangeResult')
        fields = re.findall(r'"(\w+)":', re.search(r'var json: \[String: Any\] \{ \[(.*?)\] \}', key_change).group(1))
        self.assertGreaterEqual(len(fields), 3, key_change)
        revoke = row('| `keys revoke`, `keys rename` |')
        for field in fields:
            self.assertIn(f'`{field}`', revoke)
        note = re.search(r'changed \? nil : "([^"]+)"', key_change).group(1)
        self.assertIn(f'"{note}"', revoke)
        self.assertIn(f'"{note}"', row('| `visualizer keys revoke'))
        self.assertIn(f'"{note}"', row('| `key_not_found` |'))

        self.assertIn('"sessionsUnavailableReason"', struct('StatusResult'))
        unavailable = row('| `state_unavailable` |')
        self.assertIn('`sessionsUnavailableReason`', unavailable)
        self.assertIn('partial (exit 5)', unavailable)
        self.assertIn('larger than visualizer ever writes', unavailable)
        # A list cut short is partial with a plain `note`; `unavailableReason`
        # is only for a part that could not be answered.
        sessions = row('| `visualizer sessions')
        rules = read('Sources/ClaudeVisualizerCore/AppControlRules.swift')
        row_limit = re.search(r'public static let rowLimit = (\d+)', rules).group(1)
        for phrase in ['partial', '`note`', 'the counts cover all', f'at most {row_limit} rows',
                       '`unavailableReason` is only for', 'counted in full in `agents`']:
            self.assertIn(phrase, sessions)
        self.assertNotIn('`unavailableReason` says so', sessions)
        self.assertIn('`sessionsNote`', row('| `visualizer status`'))
        self.assertIn('`note`', row('| `sessions` |'))
        self.assertIn('`sessionsNote`', row('| `status` |'))

        restore = row('| `visualizer backups restore')
        for phrase in ['still the newest', '`backup_not_newest`', 'does not pick an older backup']:
            self.assertIn(phrase, restore)
        self.assertNotIn('no longer', row('| `backup_not_newest` |'))

        names = row('Names: ')
        self.assertIn('provider key', names)
        for example in ['iphone15promax2024', 'laptop-2026']:
            self.assertIn(f'`{example}`', names)
            self.assertTrue(valid_key_name(example), example)
        self.assertFalse(valid_key_name('vz-k7mq2x-9tdr4h-a3wn8e-p5vc6j'))
        self.assertFalse(valid_key_name(PROVIDER_KEY_NAME))
        self.assertIn("The tool's own hints show the same private-file form", reference)

        for phrase in ['end in `Ms`', '`generatedAt` is an ISO-8601 string',
                       'US dollars per million tokens', 'integer `…Micros` fields']:
            self.assertIn(phrase, reference)
        self.assertNotIn('times are epoch milliseconds in fields such as', reference)

        # A different signed build can require separate item approval.
        readme = read('README.md')
        self.assertIn('A saved Keychain item can require approval again after an update', readme)
        self.assertNotIn('the first time 1.3.26 reads', readme)

    def test_session_result_fields_match_the_swift_types(self):
        """The `status` and `sessions` result shapes in docs/CLI.md name
        exactly the fields the Swift result types carry: every Swift field is
        documented, and every documented field exists, including the cut-list
        notes (`note`, `sessionsNote`)."""
        lines = read('docs/CLI.md').splitlines()
        pairs = [('SessionsResult', '| `sessions` |', 'note'), ('StatusResult', '| `status` |', 'sessionsNote')]
        for name, prefix, field in pairs:
            self.assertIn(field, swift_result_fields(name), f'{name} carries {field}')
            swift = swift_result_fields(name)
            self.assertGreaterEqual(len(swift), 4, name)
            documented = documented_fields(next(line for line in lines if line.startswith(prefix)))
            if name == 'StatusResult' and overview_pending():
                documented -= set(OVERVIEW_ROWS)
            with self.subTest(result=name, check='every Swift field is documented'):
                self.assertEqual(swift - documented, set(), name)
            with self.subTest(result=name, check='every documented field exists'):
                self.assertEqual(documented - swift, set(), name)

    def test_every_result_shape_matches_its_swift_type(self):
        """Every result-shape row in docs/CLI.md names exactly the fields its
        Swift result type reads back, and gives the shape of each field that
        holds an object or a list of objects. `names set` once listed `name`
        as if it were the name itself, and `providers key set` `provider` as
        if it were the provider's id; both are row objects."""
        lines = read('docs/CLI.md').splitlines()
        table = lines[lines.index('## Result shapes'):]
        table = table[:next(index for index, line in enumerate(table[1:], 1) if line.startswith('## '))]
        rows = [line for line in table if line.startswith('| `')]
        self.assertEqual({row[:row.index(' |', 2) + 2] for row in rows} - {DOCUMENT_ROW}, set(RESULT_ROWS),
                         'every result-shape row maps to its Swift type in RESULT_ROWS')
        for prefix, name in RESULT_ROWS.items():
            row = next(line for line in rows if line.startswith(prefix))
            swift = swift_result_fields(name)
            documented = documented_fields(row)
            if name == 'StatusResult' and overview_pending():
                documented -= set(OVERVIEW_ROWS)
            with self.subTest(result=name, check='same fields'):
                self.assertEqual(swift, documented, name)
            for field in swift_object_fields(name):
                with self.subTest(result=name, field=field, check='shape given'):
                    self.assertTrue(documented_shape(row, field), f'{name}.{field} holds an object: give its shape')

    def test_status_lists_the_overview(self):
        """`status` carries the dashboard Overview's alerts and recent events.
        The docs give both rows' fields; once StatusResult has them, the Swift
        row types must read back exactly those fields."""
        reference = read('docs/CLI.md')
        lines = reference.splitlines()
        answer = next(line for line in lines if line.startswith('| `visualizer status`'))
        shape = next(line for line in lines if line.startswith('| `status` |'))
        for field, inner in OVERVIEW_ROWS.items():
            with self.subTest(field=field, check='docs'):
                self.assertIn(f'`{field}`', answer)
                self.assertEqual(documented_inner_fields(shape, field), inner)
        self.assertIn("the Overview's alerts and recent events", prose(reference))
        self.assertIn("the Overview's alerts and recent events", prose(read('docs/CAPABILITY-MATRIX.md')))
        guide = read('docs/USER_GUIDE.md')
        self.assertIn("the Overview's alerts and recent events", prose(guide[guide.index('## Agents and scripts'):]))
        overview_pending()
        status = swift_object_fields('StatusResult')
        for field in OVERVIEW_ROWS:
            with self.subTest(field=field, check='swift'):
                self.assertIn(field, status, f'StatusResult reads {field} back as a list of rows')
                self.assertIsNotNone(status[field], f'StatusResult reads {field} with a row type (Row.init(json:))')
                self.assertEqual(swift_result_fields(status[field]), documented_inner_fields(shape, field))

    def test_agents_are_told_not_to_run_keys_create(self):
        """`keys create` prints the secret. README's command-line section, the
        first page an agent reads, gives the private-file form with its
        sentence, and every doc section that shows a bare `visualizer keys
        create` in a shell block says not to run it through an agent."""
        readme = read('README.md')
        section = next(part for part in sections(readme) if part.startswith('Use it from the command line'))
        self.assertIn('visualizer keys create phone --scope dashboard', section)
        self.assertIsNotNone(PRIVATE_FILE.search(section), 'README: the private-file form')
        self.assertIn(DO_NOT_READ, flat(section))
        self.assertIn('your own Terminal', section)
        self.assertIn('](docs/AGENT-SETUP.md#6-network-and-keys)', section)
        # The floor counts exported docs only: private working docs (e.g. the
        # Linux collector notes) are checked too but are absent from the export.
        public = set(exports())
        count = 0
        for doc in all_docs():
            for part in sections(read(doc)):
                bare = [line for line in shell_lines(part) if not line.startswith('(umask 077')
                        and any(words[:2] == ['keys', 'create'] for words in visualizer_invocations(line))]
                if not bare:
                    continue
                count += doc in public
                with self.subTest(doc=doc, line=bare[0]):
                    text = flat(part)
                    self.assertTrue('through an agent' in text or DO_NOT_READ in text,
                                    'a shown keys create says not to run it through an agent')
        # Four public sections since #192 removed the CLI reference's api-read key example.
        self.assertGreaterEqual(count, 4)

    def test_blob_world_exemption_is_stated_plainly(self):
        """Blob World ignores "Require a key from this Mac too" and serves the
        session state on loopback with no key. Every doc that explains the
        exemption says so in the same words; none calls it display-only."""
        server = read('visualizer/visualizer/ClaudeVisualizer/Services/BlobWorldHTTPServer.swift')
        self.assertIn('case "/state", "/api/state":', server, 'Blob World serves the session state')
        self.assertNotIn('requireKeyOnThisMac', server,
                         'Blob World now reads "Require a key from this Mac too": update the docs and this check')
        for doc in present(['README.md', 'PRIVACY.md', 'AGENTS.md', 'docs/USER_GUIDE.md', 'docs/CLI.md',
                            'docs/current-runtime-map.md', 'docs/CAPABILITY-MATRIX.md', 'docs/AGENT-SETUP.md',
                            'docs/RELEASE-NOTES-1.3.27.md']):
            with self.subTest(doc=doc):
                # Release notes keep the words of their release (before #138's "Other machines").
                expected = BLOB_WORLD_EXEMPT_BEFORE_138 if 'RELEASE-NOTES' in doc else BLOB_WORLD_EXEMPT
                self.assertIn(expected, prose(read(doc)))
        stale = ["display-only, the app's own scene", "it is the app's own display", 'serves bundled assets on this mac',
                 "own display-only scene", 'blob world excepted)']
        for doc in all_docs():
            text = prose(read(doc)).lower()
            for phrase in stale:
                with self.subTest(doc=doc, stale=phrase):
                    self.assertNotIn(phrase, text)

    def test_loopback_without_the_switch_is_open_to_every_account(self):
        """With "Require a key from this Mac too" off, a loopback request needs
        no key on the dashboard and Other Mac listeners, whoever
        sends it. The docs say any program, under any user account; the release
        notes say the Other Mac listener changed (1.3.26 asked loopback callers
        for its shared token) and tell owners of shared Macs to turn it on."""
        self.assertIn('listenerScope != .loopback || requireKeyOnThisMac',
                      read('Sources/ClaudeVisualizerCore/ListenerAccess.swift'))
        self.assertIn('outcome: .sameMac', read('Sources/ClaudeVisualizerCore/PeerServingRules.swift'))
        for doc in present(['README.md', 'PRIVACY.md', 'AGENTS.md', 'docs/USER_GUIDE.md', 'docs/CLI.md',
                            'docs/AGENT-SETUP.md', 'docs/current-runtime-map.md',
                            'docs/CAPABILITY-MATRIX.md', 'docs/RELEASE-NOTES-1.3.27.md']):
            with self.subTest(doc=doc):
                text = prose(read(doc)).lower()
                self.assertTrue('under any user account' in text or 'other user accounts on this mac' in text, doc)
        for doc in present(['README.md', 'PRIVACY.md', 'docs/USER_GUIDE.md', 'docs/CLI.md',
                            'docs/RELEASE-NOTES-1.3.27.md']):
            with self.subTest(doc=doc, check='shared Mac'):
                self.assertIn('on a mac shared with other user accounts, turn', prose(read(doc)).lower())
        notes = 'docs/RELEASE-NOTES-1.3.27.md'
        if (ROOT / notes).is_file():
            self.assertIn("1.3.26 asked this Mac's own programs for the shared token too", prose(read(notes)))
        stale = ['programs running on this mac as you reach', 'needs no key, as before', 'needs no key**, as before']
        for doc in all_docs():
            text = flat(read(doc)).lower()
            for phrase in stale:
                with self.subTest(doc=doc, stale=phrase):
                    self.assertNotIn(phrase, text)

    def test_mixed_version_pairing_keeps_working_after_the_update(self):
        """A 1.3.26 Mac paired with a newer Mac through one key (created on the
        newer Mac, saved as the older Mac's shared token) keeps working once
        it updates: that key is imported as `legacy-shared-token`. The docs
        say so and recommend one key per direction afterwards."""
        guide = read('docs/OTHER-MACHINES.md')
        section = next(part for part in sections(guide) if part.startswith('Pair with access keys'))
        older = prose(section[section.index('With an older Mac running 1.3.26'):
                              section.index('Both Macs were already paired')])
        for phrase in ['When the older Mac updates, the pairing keeps working', 'imports its Shared access token',
                       'legacy-shared-token', 'one key per direction', 'revoke legacy-shared-token']:
            self.assertIn(phrase, older)
        for doc in ['docs/CLI.md', 'docs/AGENT-SETUP.md']:
            self.assertIn('keeps working after that Mac updates', prose(read(doc)), doc)
        notes = 'docs/RELEASE-NOTES-1.3.27.md'
        if (ROOT / notes).is_file():
            line = next(line for line in read(notes).splitlines() if 'still runs 1.3.26' in line)
            for phrase in ['keeps working after the old Mac updates', 'legacy-shared-token', 'one key per direction']:
                self.assertIn(phrase, line)
        app = read('visualizer/visualizer/ClaudeVisualizer/Services/ExternalServices.swift')
        save = app[app.index('func savePeerToken('):]
        save = save[:save.index('\n    }\n')]
        self.assertLess(save.index('markLegacyChecked(.peer)'), save.index('.save('),
                        "saving the key from the other Mac closes the import first, so this Mac's own key is never imported")
        keys = read(KEYS_SWIFT)
        body = keys[keys.index('public func importLegacy('):]
        body = body[:body.index('\n    }\n')]
        self.assertNotIn('canonical(token)', body, 'importLegacy imports a token of any shape')

    def test_key_list_failures_and_limits_are_described(self):
        """What an agent needs about the key list: `key_store_unavailable`
        means the list is not private or another copy owns it (creating a key
        cannot fix it); an unreadable file is set aside; only the newest
        revoked keys are kept; one running copy changes keys; `status` is
        partial for partial usage too; `providers refresh` never reads GLM or
        Kimi."""
        keys = read(KEYS_SWIFT)
        for needle in ['lockFileName = "access-keys.lock"', 'LOCK_EX | LOCK_NB', 'anotherOwnerNote']:
            self.assertIn(needle, keys, f'the one-writer rule the docs describe is in the code: {needle}')
        reference = read('docs/CLI.md')
        lines = reference.splitlines()

        def row(prefix):
            return next(line for line in lines if line.startswith(prefix))

        keys = read(KEYS_SWIFT)
        self.assertIn('is not private', keys, 'the key store refuses a key list that is not private')
        for prefix in ['| `key_store_unavailable` | 1 |', '| `key_store_unavailable` | the key']:
            with self.subTest(row=prefix):
                text = row(prefix)
                for phrase in ['not private to your user', 'another copy of visualizer', 'quit and reopen']:
                    self.assertIn(phrase, text)
                self.assertNotIn('until you create a new one', text)
        privacy = prose(read('PRIVACY.md'))
        self.assertNotIn('unreadable or non-private key file is set aside', privacy)
        self.assertIn('An unreadable key file is set aside', privacy)
        self.assertIn('not private to your user is refused and left in place', privacy)

        kept = re.search(r'static let maximumRevokedKeys = (\d+)', keys).group(1)
        for prefix in ['| `visualizer keys revoke', '| `visualizer keys list']:
            self.assertIn(f'the {kept} most recently revoked', row(prefix))
        self.assertIn('answers `key_not_found`', row('| `visualizer keys revoke'))
        for doc in present(['docs/CLI.md', 'docs/USER_GUIDE.md', 'PRIVACY.md', 'docs/current-runtime-map.md',
                            'docs/CAPABILITY-MATRIX.md', 'docs/RELEASE-NOTES-1.3.27.md']):
            with self.subTest(doc=doc, check='one copy'):
                self.assertIn('only one running copy of visualizer can change keys', prose(read(doc)).lower())
        # The agent manual also distinguishes key-required from keyless reads:
        # a second copy does not close all network listeners.
        manual = prose(read('AGENTS.md')).lower()
        self.assertIn('a second copy cannot change access-keys.json', manual)
        self.assertIn('cannot serve key-required network reads', manual)
        self.assertIn('keyless reads do not depend on the key list', manual)

        results = read(RESULTS_SWIFT)
        partial = results[results.index('public struct StatusResult'):]
        partial = partial[partial.index('public var isPartial'):]
        partial = partial[:partial.index('\n    }\n')]
        status = row('| `visualizer status`')
        for swift, documented in [('sessions == nil', '`sessionsUnavailableReason`'),
                                  ('usage.today == nil', '`usage.unavailableReason`'),
                                  ('usage.today?.partial', '`usage.today.partial`'),
                                  ('usage.last7Days?.partial', '`usage.last7Days.partial`')]:
            with self.subTest(partial=swift):
                self.assertIn(swift, partial)
                self.assertIn(documented, status)

        accounts = read('visualizer/visualizer/ClaudeVisualizer/Services/AppControlAccounts.swift')
        refreshed = set(_quoted(re.search(r'static let refreshableProviders[^=]*=\s*\[([^\]]*)\]', accounts).group(1)))
        self.assertEqual(refreshed, {'deepseek', 'openrouter', 'nous', 'all'}, 'update the providers refresh row')
        refresh = row('| `visualizer providers refresh')
        self.assertIn('GLM and Kimi limits are not refreshed by this command', refresh)
        self.assertIn('15-minute schedule', refresh)

    def test_keys_create_example_is_what_the_tool_prints(self):
        """The `keys create` example in docs/CLI.md uses only lines the tool
        can print: the renderer's headings, a closed network as "<network>:
        <reason>" with the dashboard guide's network names and the listener's
        reason messages, and the guide's next steps. A network whose switch is
        off is never listed (only wanted networks are)."""
        reference = read('docs/CLI.md')
        start = reference.index('Created key "phone"')
        example = reference[start:reference.index('```', start)].rstrip('\n').splitlines()
        render = read('Sources/ClaudeVisualizerCore/VisualizerCLIRender.swift')
        created = render[render.index('static func keyCreated('):]
        created = created[:created.index('\n    }\n')]
        headings = {text for text in swift_texts(created) if text.endswith(':')}
        self.assertGreaterEqual(len(headings), 4, headings)
        names = render[render.index('static func networkName('):]
        names = set(re.findall(r'return "([^"]+)"', names[:names.index('\n    }\n')]))
        rules = read('Sources/ClaudeVisualizerCore/AppControlRules.swift')
        guide = rules[rules.index('public static func dashboardGuide('):]
        guide = guide[:guide.index('\n    }\n')]
        self.assertIn(r'networks.filter(\.wanted)', guide)
        steps = set(swift_texts(guide))
        titles = rules[rules.index('public static func networkTitle('):]
        titles = {title[:1].upper() + title[1:] for title in
                  re.findall(r'return "([^"]+)"', titles[:titles.index('\n    }\n')])}
        access = read('Sources/ClaudeVisualizerCore/ListenerAccess.swift')
        reasons = access[access.index('public var message: String {'):]
        reasons = set(re.findall(r'return "([^"]+)"', reasons[:reasons.index('\n    }\n')])) | {'not listening.'}

        self.assertRegex(example[0], r'^Created key "phone" for Web dashboard, never expires\.$')
        self.assertIn('", never expires"', created)
        heading = None
        for line in example[1:]:
            with self.subTest(line=line):
                if not line:
                    continue
                if not line.startswith(' '):
                    if access_key_canonical(line):
                        self.assertEqual(heading, 'Secret (shown once; it cannot be shown again):')
                        continue
                    self.assertIn(line, headings)
                    heading = line
                elif heading == 'Not reachable yet:':
                    network, reason = re.fullmatch(r'  - (.+?): (.+)', line).groups()
                    self.assertIn(network, titles)
                    self.assertIn(reason, reasons)
                elif heading == 'Next steps:':
                    self.assertIn(line[len('  - '):], steps)
                else:
                    self.assertEqual(heading, 'Open the dashboard on the other device and enter the secret:')
                    network, url = re.fullmatch(r'  (.{14}) (http://\S+/login)', line).groups()
                    self.assertIn(network.rstrip(), names)

    def test_sign_in_throttle_is_described_from_the_swift_constants(self):
        """Every doc that explains the web dashboard's sign-in throttle states
        the same rule, with the numbers `DashboardLoginBackoff` uses: each
        address on its own, a non-Tailscale IPv6 /64 as a group, signed-in
        browsers untouched, a success clearing only its own address."""
        source = read('Sources/ClaudeVisualizerCore/ServerAccessLog.swift')
        backoff = source[source.index('public final class DashboardLoginBackoff'):]
        lockouts = int(re.search(r'static let subnetLockouts = (\d+)', backoff).group(1))
        per_address = int(re.search(r'static let failuresPerLockout = (\d+)', backoff).group(1))
        memory = int(re.search(r'static let subnetMemory: TimeInterval = (\d+)', backoff).group(1))
        delay = re.search(r'failures < (\d+) \? 0 : min\((\d+), (\d+) \* \(1 << min\(\d+, failures - (\d+)\)\)\)', backoff)
        free, longest, first, offset = (int(value) for value in delay.groups())
        self.assertEqual((free, offset), (per_address, per_address), 'an address waits from its fifth failure on')
        # The /64 waits on the same ladder: 30 seconds on its first trip.
        self.assertIn('Self.delay(after: Self.failuresPerLockout - 1 + hold.holds)', backoff)
        minutes = longest // 60
        facts = [rf'after {per_address} wrong keys,? (that address|it) must wait {first} seconds before its next key',
                 rf'twice as long after each further wrong key, up to {minutes} minutes',
                 'ipv4 and tailscale addresses are counted only this way',
                 r'other ipv6 addresses \(on the local network\) are also counted together by their /64',
                 rf'adds? up to {lockouts * per_address} wrong keys',
                 rf'at most {per_address} (counted per address|wrong keys to its /64)',
                 rf'must wait too \({first} seconds, then twice as long each time it trips again, up to {minutes} minutes\)'
                 r' before a new sign-in or authorization header key is judged',
                 'already signed in is not affected', 'clears only its own address']
        stale = ['once four', 'four of its addresses', 'four addresses', 'new addresses in it', 'per full client address',
                 'each client address is counted on its own', 'each address is counted on its own, so one',
                 'counted per address on its own']
        reference = read('docs/CLI.md')
        limits = reference[reference.index('## Known limits'):]
        bullet = flat(limits[limits.index('- **Wrong keys'):limits.index('- **"Require a key')]).lower().replace('`', '')
        for fact in facts + [f'{memory // 60} quiet minutes', '429', 'other machines listener on port 8078 has no such limit']:
            self.assertTrue(re.search(fact, bullet), f'docs/CLI.md Known limits: {fact}')
        for doc in present(['docs/USER_GUIDE.md', 'PRIVACY.md', 'docs/current-runtime-map.md', 'docs/AGENT-SETUP.md',
                    'docs/CLI.md', 'docs/RELEASE-NOTES-1.3.27.md', 'docs/FEATURE-NOTES.md']):
            text = flat(read(doc)).lower().replace('`', '')
            for fact in facts:
                with self.subTest(doc=doc, fact=fact):
                    self.assertTrue(re.search(fact, text), f'{doc}: {fact}')
        for doc in all_docs():
            text = flat(read(doc)).lower()
            for phrase in stale:
                with self.subTest(doc=doc, stale=phrase):
                    self.assertNotIn(phrase, text)

    def test_private_file_form_is_the_same_everywhere(self):
        """An agent that runs `keys create` sends the secret into a private
        file in the home folder that it never reads: every doc spells that
        form the same way, next to the same sentence, and the old forms
        (`> key.txt` in the current folder, no `set -C`) are gone."""
        count = 0
        for doc in all_docs():
            text = read(doc)
            for start in [match.start() for match in re.finditer(r'umask 077 &&', text)]:
                count += 1
                begin = text.rindex('(', 0, start)
                with self.subTest(doc=doc, at=text[begin:begin + 80]):
                    self.assertIsNotNone(PRIVATE_FILE.match(text, begin), 'not the private-file form')
                    section = next(part for part in sections(text[:begin] + '\0' + text[begin:]) if '\0' in part)
                    self.assertIn(DO_NOT_READ, flat(section), 'the do-not-read sentence belongs next to it')
            for old in ['> key.txt', 'umask 077 && visualizer']:
                self.assertNotIn(old, text, doc)
            # A `keys create` whose output goes anywhere but the private file
            # (another redirect, a pipe, tee) would land the secret somewhere
            # an agent can read or commit it.
            for line in text.splitlines():
                shell = line.strip()
                # Shell lines only: table rows, lists and quotes use | > - *.
                if shell.startswith(('|', '-', '*', '>')) or 'visualizer keys create' not in shell:
                    continue
                # `<placeholder>` angle brackets are not redirects.
                after = re.sub(r'<[^<>]*>', 'X', shell.split('keys create', 1)[1])
                if re.search(r'>|\|\s|\btee\b', after):
                    with self.subTest(doc=doc, line=line.strip()[:80]):
                        self.assertIn('umask 077 && set -C &&', line, 'keys create output goes only to the private file')
        self.assertGreaterEqual(count, 6)
        self.assertIn(PRIVATE_FILE_TEMPLATE, read('docs/CLI.md'))
        self.assertIsNotNone(PRIVATE_FILE.fullmatch(PRIVATE_FILE_TEMPLATE))
        for doc in all_docs():
            if Path(doc).name.startswith('RELEASE-NOTES-'):
                continue
            for match in PRIVATE_FILE.finditer(read(doc)):
                with self.subTest(doc=doc, form=match.group(0)[:80]):
                    self.assertIsNotNone(match.group('yes'), 'keys create runs only with --yes (#192)')
        for doc in ['docs/AGENT-SETUP.md', 'AGENTS.md', 'docs/CLI.md']:
            self.assertIn(DO_NOT_READ, flat(read(doc)), doc)

    def test_private_file_form_matches_the_swift_hint(self):
        """The tool's hints come from one Core helper; the docs show its form
        and its sentence word for word."""
        self.assertTrue((ROOT / HINTS_SWIFT).is_file(), f'{HINTS_SWIFT} is the one hint helper')
        self.assertEqual(hint_problems(read(HINTS_SWIFT)), [])
        # No second helper spells the form on its own, so none can drift.
        others = []
        for folder in ['Sources', 'visualizer']:
            for path in sorted((ROOT / folder).rglob('*.swift')):
                relative = str(path.relative_to(ROOT))
                if relative != HINTS_SWIFT and 'umask 077' in path.read_text(encoding='utf-8'):
                    others.append(relative)
        self.assertEqual(others, [], 'only AccessKeyHints.swift spells the private-file form')

    def test_swift_hint_reader_catches_a_different_form(self):
        """The check above reads the helper the ways Swift may spell it, and
        refuses a hint that drifts from the docs."""
        quoted = DO_NOT_READ.replace(': ', ': " +\n            "')
        same = [
            'static let template = "(umask 077 && set -C && visualizer keys create NAME --scope SCOPE --yes > '
            '\\"$HOME/visualizer-NAME-key.txt\\")"\nstatic let note = "' + quoted + '"',
            'func command(_ scope: String) -> String {\n    "(umask 077 && set -C && visualizer keys create NAME " +\n'
            '        "--scope \\(scope) --yes > \\"$HOME/visualizer-NAME-key.txt\\")" // keys create NAME > key.txt\n}\n'
            'let note = #"' + DO_NOT_READ + '"#',
            'let text = """\n    (umask 077 && set -C && visualizer keys create \\(name) --scope \\(scope) --yes > '
            '"$HOME/visualizer-\\(name)-key.txt")\n    ' + DO_NOT_READ + '\n    """',
        ]
        for source in same:
            with self.subTest(source=source[:60]):
                self.assertEqual(hint_problems(source), [])
        drifted = [
            same[0].replace('set -C && ', ''),
            same[0].replace('\\"$HOME/visualizer-NAME-key.txt\\"', 'key.txt'),
            same[0].replace('Do not print or read', 'Do not show'),
            same[0].replace('into that file only', 'into that file'),
            'static let note = "' + quoted + '"',
        ]
        for source in drifted:
            with self.subTest(source=source[:60]):
                self.assertNotEqual(hint_problems(source), [])

    def test_cli_reference_lists_every_error_code(self):
        """Every failure code the app's router, the control socket and the
        tool can answer with is in docs/CLI.md, in a table row with its exit."""
        reference = read('docs/CLI.md')
        codes = control_error_codes()
        self.assertGreaterEqual(len(codes), 60, 'the Swift failure codes were not found')
        for known in ['backup_failed', 'budget_not_saved', 'budgets_unreadable', 'clear_failed', 'import_failed',
                      'import_file_refused', 'key_not_removed', 'key_not_saved', 'malformed_answer', 'restore_failed',
                      'store_unavailable', 'query_failed', 'unencodable_result', 'key_store_unavailable', 'busy']:
            self.assertIn(known, codes, 'the scan of the Swift sources missed a code')
        for code, exits in sorted(codes.items()):
            with self.subTest(code=code):
                rows = re.findall(rf'(?m)^\| `{code}` \| (\d) \|', reference)
                self.assertTrue(rows, f'docs/CLI.md has no error-code row for {code}')
                for exit_code in exits:
                    self.assertIn(str(exit_code), rows, f'{code} exits {exit_code}')

    def test_api_boundary_and_release_identity_are_explicit(self):
        # #192: the read-only HTTP API is retired; the CLI reference says so
        # and carries its questions' rules.
        cli = read('docs/CLI.md')
        for term in ['Nothing listens on 8079', 'read-only query service', 'unavailable', 'partial',
                     'queryRollup', 'unknown_source', 'series_sources_unavailable']:
            self.assertIn(term, cli)
        identity = read('scripts/release-identity.sh')
        version = re.search(r'VISUALIZER_VERSION_LABEL="([^"]+)"', identity).group(1)
        for doc in ['README.md', 'USER_GUIDE.md', 'docs/USER_GUIDE.md', 'docs/RELEASE-PROCESS.md']:
            self.assertIn(version, read(doc), doc)
        self.assertIn('other machines', read('docs/CAPABILITY-MATRIX.md').lower())
        self.assertIn('8078', read('docs/OTHER-MACHINES.md'))


class SelfHostedModelDocumentationTests(unittest.TestCase):
    def test_detection_names_local_prices_and_tokens_only_are_explained(self):
        owner_line = "For per-model tracking, configure your inference server to report each model's real name."
        for path in ('README.md', 'docs/USER_GUIDE.md'):
            with self.subTest(path=path):
                text = read(path)
                self.assertIn('## Self-hosted models', text)
                self.assertIn(owner_line, text)
                for phrase in ('Hermes', 'OpenCode', 'default', 'one bucket', 'Self-hosted', 'your price', 'cache read', 'cache write', 'no price', 're-ingestion'):
                    self.assertIn(phrase, text)


if __name__ == '__main__':
    unittest.main()
