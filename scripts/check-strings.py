#!/usr/bin/env python3
"""Fail when the app's String Catalog and code drift apart.

- Every key in Localizable.xcstrings is used: through the Swift symbol Xcode generates for it
  (`.libraryToday` for "library.today", `.librarySelected(count)` for one with a number), or by
  name where a symbol cannot go (an App Intent's title, which must be a literal).
- Every key is translated into every shipped language, plural forms included, with the same
  placeholders as in English.
- Every key used by name exists.
- Every permission purpose string in Info.plist is translated in each InfoPlist.strings.
- Views never pass raw string literals to SwiftUI text APIs; their words are in the catalog.
"""
from pathlib import Path
import json
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'ios'
APP = IOS / 'App'
CATALOG = APP / 'Resources' / 'Localizable.xcstrings'
LANGUAGES = ('en', 'it')
PLACEHOLDER = re.compile(r'%(?:\d+\$)?(lld|ld|d|@|lf|f)')
# A key written out where Swift wants a LocalizedStringResource literal: an App Intent's title or
# description, a control's name.
KEY_BY_NAME = re.compile(r'(?:LocalizedStringResource = |IntentDescription\(|\.displayName\(|\.description\(|localized: )"([^"\\]+)"')
RAW_TEXT_API = re.compile(
    r'\b(Text|Button|Label|Section|Toggle|Picker|Stepper|TextField|LabeledContent|'
    r'ContentUnavailableView|Tab|navigationTitle|confirmationDialog|alert|accessibilityLabel)\(\s*"'
)


def symbol(key):
    """The name of the symbol Xcode generates for a key: its parts in lower camel case, without placeholders."""
    first, *rest = PLACEHOLDER.sub('', key).strip().split('.')
    return first + ''.join(part[:1].upper() + part[1:] for part in rest)


def units(entry):
    """All string units of one localization, including plural variations."""
    if 'stringUnit' in entry:
        yield entry['stringUnit']
    for variation in entry.get('variations', {}).values():
        for case in variation.values():
            yield from units(case)


def placeholders(value):
    return sorted(PLACEHOLDER.findall(value))


def main():
    if not (APP / 'Sources').is_dir():
        print('No app sources yet; nothing to check')
        return 0
    errors = []

    sources = [path for folder in ('App/Sources', 'Shared', 'Extensions') for path in sorted((IOS / folder).rglob('*.swift'))]
    code = {path: path.read_text(encoding='utf-8') for path in sources}
    everything = '\n'.join(code.values())

    strings = json.loads(CATALOG.read_text(encoding='utf-8'))['strings']
    by_name = {match for text in code.values() for match in KEY_BY_NAME.findall(text)}
    for key in sorted(by_name - strings.keys()):
        errors.append(f'{CATALOG.name}: missing key "{key}"')

    for key, entry in sorted(strings.items()):
        # An implicit member: `.libraryToday`, not `L10n.libraryToday` or `value?.libraryToday`.
        used = re.search(r'(?<![\w)\]?!>])\.' + re.escape(symbol(key)) + r'\b', everything) or key in by_name
        if not used:
            errors.append(f'{CATALOG.name}: unused key "{key}"')
        localizations = entry.get('localizations', {})
        english = [placeholders(unit.get('value', '')) for unit in units(localizations.get('en', {}))]
        for language in LANGUAGES:
            found = list(units(localizations.get(language, {})))
            if not found or any(unit.get('state') != 'translated' or not unit.get('value') for unit in found):
                errors.append(f'{CATALOG.name}: "{key}" is not translated into {language}')
            elif any(placeholders(unit['value']) not in english for unit in found):
                errors.append(f'{CATALOG.name}: "{key}" has other placeholders in {language} than in English')

    info = (APP / 'Info.plist').read_text(encoding='utf-8')
    for key in re.findall(r'<key>(NS\w+UsageDescription)</key>', info):
        for language in LANGUAGES:
            plist_strings = APP / 'Resources' / f'{language}.lproj' / 'InfoPlist.strings'
            if f'"{key}" = "' not in plist_strings.read_text(encoding='utf-8'):
                errors.append(f'{plist_strings.relative_to(ROOT)}: missing permission string {key}')

    for source, text in code.items():
        for number, line in enumerate(text.splitlines(), 1):
            if RAW_TEXT_API.search(line):
                errors.append(f'{source.relative_to(ROOT)}:{number}: raw string literal in UI text; add it to {CATALOG.name}')

    if errors:
        print('\n'.join(errors), file=sys.stderr)
        return 1
    print(f'String catalog OK: {len(strings)} keys in {", ".join(LANGUAGES)}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
