import subprocess,pathlib
app=pathlib.Path('outputs/DriftLive.app/Contents')
libs=app/'Frameworks'
files=list(libs.glob('*.dylib'))+[app/'MacOS/DriftEngine']
for f in files:
 if f.suffix=='.dylib':
  subprocess.run(['install_name_tool','-id','@executable_path/../Frameworks/'+f.name,str(f)],check=True)
 lines=subprocess.check_output(['otool','-L',str(f)],text=True).splitlines()[1:]
 for line in lines:
  old=line.strip().split(' (compatibility')[0]
  name=old.split('/')[-1]
  if (libs/name).exists() and not old.startswith('@executable_path/'):
   subprocess.run(['install_name_tool','-change',old,'@executable_path/../Frameworks/'+name,str(f)],check=True)
