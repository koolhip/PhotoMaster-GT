from pathlib import Path
import json,plistlib,sys
app=Path(sys.argv[1]); resources=app/'Contents/Resources'
bundle = resources / 'PhotoKitBridge_PhotoMasterLocalization.bundle'
# SwiftPM can produce a flat resource bundle or a macOS Contents/Resources bundle.
layouts = ('Contents/Resources/Catalogs', 'Resources/Catalogs', 'Catalogs')
matches = [bundle / layout for layout in layouts if (bundle / layout).is_dir()]
if len(matches) != 1:
    raise SystemExit(f'Expected one Catalogs directory in {bundle}, found {matches}')
catalogs = matches[0]
print(f'Using localization catalogs: {catalogs.relative_to(bundle)}', flush=True)
info_path=app/'Contents/Info.plist';info=plistlib.loads(info_path.read_bytes())
codes=['en','ko','ja','zh-Hans','zh-Hant','es','fr','de','pt','it']
translations = {}
for code in codes:
    path = catalogs / f'{code}.json'
    if not path.is_file():
        raise SystemExit(f'Missing packaged localization catalog: {path}')
    translations[code] = json.loads(path.read_text(encoding='utf-8'))
english = translations['en']
info['CFBundleDevelopmentRegion']='en';info['CFBundleLocalizations']=codes
for code, values in translations.items():
    localized={k[5:]:v for k,v in english.items() if k.startswith('info.')}
    localized.update({k[5:]:v for k,v in values.items() if k.startswith('info.')})
    folder=resources/(code+'.lproj');folder.mkdir()
    (folder/'InfoPlist.strings').write_text('\n'.join(json.dumps(k,ensure_ascii=False)+' = '+json.dumps(v,ensure_ascii=False)+';' for k,v in localized.items())+'\n')
    if code=='en': info.update(localized)
info_path.write_bytes(plistlib.dumps(info,sort_keys=False))
