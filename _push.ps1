Set-Location D:\.dsh-wd\ios-trollstore-starter
Remove-Item _check.py -Force -ErrorAction SilentlyContinue

git add -A | Out-Null
$msg = @"
fix: 修复 workflow 中的非法转义导致 YAML 解析失败

- 重写「生成 Xcode 工程」步骤，去掉多余的反斜杠转义
- project.yml 精简 UILaunchScreen 写法，避免空字典引发校验失败
- SBStore 增加 App Group 可用性检测，便于排查主 App 与扩展配置不通
"@
git -c user.name="Emoxuan" -c user.email="122203132+emoxuan@users.noreply.github.com" commit -m $msg | Select-Object -Last 2
git push origin main 2>&1 | Select-Object -Last 2
