import os
import re
import sys

# This tool writes the contents of the "po" files to the required ".strings" format
# for iOS.
#
# UpdateDolphinStrings.py <po files directory> <localizables directory>

# iCube: matches a single `"key" = "value";` .strings line, tolerating escaped quotes in either field.
STRINGS_LINE_RE = re.compile(r'^"((?:[^"\\]|\\.)*)" = "((?:[^"\\]|\\.)*)";\s*$')


def is_layout_line(line):
  """A blank line or a comment: how the app-only strings are grouped in the file."""
  stripped = line.strip()
  return not stripped or stripped.startswith('//') or (stripped.startswith('/*') and stripped.endswith('*/'))

def preserved_lines(existing, po_keys_escaped):
  """The existing entries the .po does not provide, in order, with the blank lines and comments
  among them. Layout lines are kept only once the first such entry has been seen: the .po part of
  the file is written again from the .po, so its layout is the .po's."""
  preserved = []
  for line in existing.split('\n'):
    match = STRINGS_LINE_RE.match(line)
    if match and match.group(1) not in po_keys_escaped:
      preserved.append(line)
    elif preserved and is_layout_line(line):
      preserved.append(line)
  # The file's final newline is written by the caller; trailing blank lines are not kept.
  while preserved and not preserved[-1].strip():
    preserved.pop()
  return preserved

def convert_string(str):
  # Strip (&X) for Japanese
  str = re.sub(r"\(&(\S)\)", "", str)
  
  # Remove & in &X
  str = re.sub(r"&(\S)", r"\g<1>", str)
  
  # Strip trailing : and ： (full-width)
  if str.endswith(':') or str.endswith('：'):
    str = str[:-1]
  
  return str

def main():
  import polib  # only the build venv has it; the helpers above are tested without it

  loaded_pos = {}
  for root, dirs, files in os.walk(sys.argv[1]):
    for po_path in files:
      # Skip the template file
      if po_path.endswith('.pot'):
        continue
      
      language = os.path.splitext(os.path.basename(po_path))[0]
    
      # Manual overrides
      if language == "pt":
        language = "pt-BR"
      elif language == "zh_CN":
        language = "zh-Hans"
    
      po = polib.pofile(os.path.join(sys.argv[1], po_path))
    
      po_entries = {}
    
      # Load the po and its strings into a dictionary
      for entry in po:
        msgstr = entry.msgstr
        if not entry.msgstr:
          msgstr = entry.msgid
        
        msgid = convert_string(entry.msgid)
        msgstr = convert_string(msgstr)
      
        po_entries[msgid] = msgstr
      
      loaded_pos[language] = po_entries

  for language, entries in loaded_pos.items():
      strings_path = os.path.join(sys.argv[2], language + '.lproj', 'Core.strings')
    
      # Skip unsupported languages
      if not os.path.exists(strings_path):
        continue
    
      print('Processing ' + language + ' for ' + strings_path)
    
      # iCube: MERGE, don't overwrite. The .po catalog is the source of truth, but Core.strings also
      # carries DolphiniOS-specific UI strings absent from every .po (library grid, controller-force,
      # etc.); a plain overwrite stripped them on every build. Preserve any existing entry whose key the
      # .po does not provide (the .po still wins on overlap). The genstrings audit later folds these in.
      po_keys_escaped = set(msgid.replace(r'"', r'\"') for msgid in entries)
      with open(strings_path, 'r') as existing_file:
        existing = existing_file.read()
      preserved = preserved_lines(existing, po_keys_escaped)

      output = ''.join('"' + msgid.replace(r'"', r'\"') + '" = "' + msgstr.replace(r'\"', r'\\"').replace(r'"', r'\"') + '";\n'
                       for msgid, msgstr in entries.items())
      output += ''.join(line + '\n' for line in preserved)
      # Rewriting an unchanged file would touch its date and rebuild everything that bundles it.
      if output != existing:
        with open(strings_path, 'w') as strings_file:
          strings_file.write(output)


if __name__ == '__main__':
  main()
