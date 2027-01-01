"""本地构建 Windows 接收端 ShareBridge.exe（PyInstaller onedir）。

用法：
    python build_exe.py
"""
import os
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
WORK = os.path.join(HERE, "build")
DIST = os.path.join(HERE, "dist")
TRAY_FILES = ("app_tray.png", "app_tray.ico")


def main():
    for d in (WORK, DIST):
        shutil.rmtree(d, ignore_errors=True)

    cmd = [
        sys.executable, "-m", "PyInstaller",
        "--noconfirm", "--clean", "--windowed",
        "--name", "ShareBridge",
        "--icon", os.path.join(HERE, "app.ico"),
        "--add-data", os.path.join(HERE, "app_tray.ico") + os.pathsep + ".",
        "--add-data", os.path.join(HERE, "app_tray.png") + os.pathsep + ".",
        "--hidden-import", "pystray._win32",
        "--hidden-import", "pystray",
        "--hidden-import", "six",
        "--hidden-import", "PIL.Image",
        "--hidden-import", "PIL.ImageDraw",
        "--collect-submodules", "pystray",
        "--distpath", DIST,
        "--workpath", WORK,
        "--specpath", WORK,
        os.path.join(HERE, "sharebridge.py"),
    ]
    print("PyInstaller build starting...")
    r = subprocess.run(cmd)
    if r.returncode != 0:
        raise SystemExit("PyInstaller build failed")

    out = os.path.join(DIST, "ShareBridge")
    for name in TRAY_FILES:
        src = os.path.join(HERE, name)
        if os.path.isfile(src):
            shutil.copy2(src, os.path.join(out, name))
    print(f"Build complete: {os.path.join(out, 'ShareBridge.exe')}")


if __name__ == "__main__":
    main()
