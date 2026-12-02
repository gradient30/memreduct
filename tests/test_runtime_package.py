"""Check that an installer/portable package can recover Web service off-repo."""
from pathlib import Path
import subprocess
import sys

for filename in sys.argv[1:]:
    result = subprocess.run(['7z', 'l', '-slt', filename], check=True, capture_output=True, text=True, encoding='utf-8')
    paths = [line[7:].replace('\\', '/') for line in result.stdout.splitlines() if line.startswith('Path = ')]
    names = ['webui/server.ps1', 'webui/lifecycle.ps1', 'webui/open_web_home.ps1',
             'webui/stop_web.ps1', 'webui/index.html', 'webui/clash.html',
             'webui/clash.ps1', 'scripts/mem-clean.ps1']
    for name in names:
        assert any(p == name or p.endswith('/' + name) for p in paths), f'{Path(filename).name} missing {name}'
    assert not any(p.endswith('clash-verge.yaml') for p in paths), 'User controller configuration must not be packaged'
    print(f'PASS: {Path(filename).name} contains the Web runtime')
