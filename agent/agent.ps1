# МеталлРасчёт — агент станка.
# Забирает из облака чертежи, отправленные с сайта на этот станок, и кладёт их в папку.
# Работает в фоне, значок — в трее у часов. Настройки: config.json рядом с этим файлом.
# Windows PowerShell 5.1 (встроен в Windows 10/11), ничего устанавливать не нужно.

$ErrorActionPreference = 'Stop'
$Version = '1.5'
# Открытый ключ проверки обновлений. Сборка (build/agent-sign.ps1) подставляет его вместо метки и подписывает файл.
# Пока здесь метка, агент не ставит никаких обновлений.
$UpdateKey = '<RSAKeyValue><Modulus>wAx/AAOEz35Co7cM0uxjChQJoiJgtkmj7Sw59Yj/GNq/qhQCtQTqThtwWdfqUcqZ7oDs+ljTRQBIAe6bsgq9Gy+Ifwr402KcpwFxYjN1exs0aedw++HuleLPB7yeTGno3WTLtyvc1+WQ8D654QiFAPCBOAkuFPSQjcL6YkX8I0+9Hu08GssfP1LXBs2LtUSXNWo7fq7JBSdPyfW0CX4QVp9rKyRUUJWG7kberzQbCE/xj9R5/wg+lmmNuKz7qd07yV8o7+PrfsKIaRHRgVvpX9dtlhvcgJTG9wVdHSfuAiOZpurJS3FXlaL9PBqCj95GPU2BGKFkFC3AOqLDtSv2ZymMAU7smEsElArmc8lQqXcH9tl0AFDr++xWKTIprQaSsT3WpZAO5VnRVrmzosOZQFv7e2PnCa0OWhHEHeo7weEEMS2T58ZxI8/rXsyctR1asGCqx3sXf/BobSRvJ0cmtAdnbLnkjcF7X7iOE+4etx/a9qhuLE6lp9ulu5hA+Jyl</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Неверная дата на компьютере станка (например, её переставляет программа лазера) не должна рвать связь.
# Прощаем ТОЛЬКО ошибки срока действия сертификата; подмена сервера (чужое имя, недоверенный сертификат) — по-прежнему отказ.
if (-not ('MrCertCheck' -as [type])) {
  Add-Type -TypeDefinition @'
using System.Net;
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;
public static class MrCertCheck {
  public static bool Check(object s, X509Certificate c, X509Chain chain, SslPolicyErrors e) {
    if (e == SslPolicyErrors.None) return true;
    if (e != SslPolicyErrors.RemoteCertificateChainErrors || chain == null) return false;
    X509ChainStatusFlags ok = X509ChainStatusFlags.NotTimeValid | X509ChainStatusFlags.NotTimeNested |
      X509ChainStatusFlags.CtlNotTimeValid | X509ChainStatusFlags.RevocationStatusUnknown | X509ChainStatusFlags.OfflineRevocation;
    foreach (X509ChainStatus st in chain.ChainStatus) if ((st.Status & ~ok) != 0) return false;
    return true;
  }
  public static void Install() { ServicePointManager.ServerCertificateValidationCallback = Check; }
}
'@
}
[MrCertCheck]::Install()

# Интервалы считаем по секундомеру, а не по часам Windows: если дату переведут вперёд или назад, агент не «зависнет»
$Clock = [Diagnostics.Stopwatch]::StartNew()
function Now-Sec { return $Clock.Elapsed.TotalSeconds }

$AgentDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $AgentDir 'config.json'
$LogPath = Join-Path $AgentDir 'agent.log'

function Write-Log([string]$msg) {
  $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $msg
  try {
    if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 1MB) { Move-Item $LogPath "$LogPath.old" -Force }
    Add-Content -Path $LogPath -Value $line -Encoding UTF8
  } catch { }
}

# ---------- Обновления: проверка подписи, запасная копия, откат ----------
$MePath = Join-Path $AgentDir 'agent.ps1'
$UpdateStatePath = Join-Path $AgentDir 'update.json'   # {from, to, launched}: обновление ещё не проработало 2 минуты
$BadVersionsPath = Join-Path $AgentDir 'bad_versions.txt'
$script:UpdatePending = $false

function Test-Signature([byte[]]$Data, [string]$SigB64) {
  if ($UpdateKey -notmatch '^<RSAKeyValue>') { return $false }
  $rsa = $null
  try {
    $sig = [Convert]::FromBase64String("$SigB64".Trim())
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
    $rsa.PersistKeyInCsp = $false
    $rsa.FromXmlString($UpdateKey)
    return [bool]$rsa.VerifyData($Data, [Security.Cryptography.CryptoConfig]::MapNameToOID('SHA256'), $sig)
  } catch { return $false } finally { if ($rsa) { $rsa.Dispose() } }
}
function Get-UpdateState {
  if (-not (Test-Path -LiteralPath $UpdateStatePath)) { return $null }
  try { return (Get-Content -LiteralPath $UpdateStatePath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}
function Save-UpdateState($State) {
  [IO.File]::WriteAllText($UpdateStatePath, ($State | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
}
function Get-BadVersions {
  if (-not (Test-Path -LiteralPath $BadVersionsPath)) { return @() }
  return @(Get-Content -LiteralPath $BadVersionsPath -Encoding UTF8 | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
}
# Запуск после обновления. Первый запуск новой версии отмечаем; если прошлый запуск этой версии
# не продержался 2 минуты (упал), возвращаем запасную копию и запоминаем плохую версию. $true — откатились, нужен перезапуск.
function Test-UpdateRollback {
  $st = Get-UpdateState
  if (-not $st) { return $false }
  if ("$($st.to)" -ne $Version) { Remove-Item -LiteralPath $UpdateStatePath -Force -ErrorAction SilentlyContinue; return $false }
  if (-not $st.launched) {
    Save-UpdateState @{ from = "$($st.from)"; to = $Version; launched = $true }
    $script:UpdatePending = $true
    return $false
  }
  Remove-Item -LiteralPath $UpdateStatePath -Force -ErrorAction SilentlyContinue
  if (-not (Test-Path -LiteralPath "$MePath.bak")) { return $false }
  Add-Content -LiteralPath $BadVersionsPath -Value $Version -Encoding UTF8
  Copy-Item -LiteralPath "$MePath.bak" -Destination $MePath -Force
  Write-Log "Версия $Version упала в первые 2 минуты — возврат к $($st.from). Эта версия больше не ставится"
  return $true
}
function Start-AgentCopy {
  Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $MePath)
}

# Один экземпляр на пользователя
$mutex = New-Object System.Threading.Mutex($false, 'Local\MetallRaschetAgent')
if (-not $mutex.WaitOne(0)) { exit }
if (Test-UpdateRollback) { $mutex.ReleaseMutex(); Start-AgentCopy; exit }

$cfg = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$secure = ConvertTo-SecureString $cfg.passwordEnc
$Password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
$Interval = [Math]::Max(5, [int]$cfg.interval)

$script:Token = $null
$script:TokenTime = -1e9
$script:LastBeat = -1e9
$script:Fails = @{}
$script:Restart = $false
$script:LastJobs = -1e9

# Время облака (из заголовка Date ответа) + секундомер: часы компьютера станка могут врать
$script:ServerTime = $null
$script:ServerTimeAt = 0
function Set-ServerTime($Response) {
  try {
    $d = $Response.Headers['Date']
    if ($d) { $script:ServerTime = [DateTime]::Parse($d, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime(); $script:ServerTimeAt = Now-Sec }
  } catch { }
}
function Get-ServerNow {
  if ($script:ServerTime) { return $script:ServerTime.AddSeconds((Now-Sec) - $script:ServerTimeAt) }
  return (Get-Date).ToUniversalTime()
}
# Сколько секунд назад создана команда (по времени облака)
function Get-CmdAgeSec($Cmd) {
  $at = $Cmd.created_at
  if ($at -isnot [DateTime]) { $at = [DateTimeOffset]::Parse("$at", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } else { $at = $at.ToUniversalTime() }
  return ((Get-ServerNow) - $at).TotalSeconds
}
$CmdMaxAgeSec = 120

function Invoke-Api([string]$Method, [string]$Url, $Body = $null, [hashtable]$Extra = @{}, [string]$OutFile = $null) {
  $headers = @{ apikey = $cfg.key }
  if ($script:Token) { $headers['Authorization'] = "Bearer $($script:Token)" }
  foreach ($k in $Extra.Keys) { $headers[$k] = $Extra[$k] }
  $p = @{ Method = $Method; Uri = $Url; Headers = $headers; UseBasicParsing = $true; TimeoutSec = 120 }
  if ($null -ne $Body) {
    $json = $Body | ConvertTo-Json -Depth 5 -Compress
    $p['Body'] = [Text.Encoding]::UTF8.GetBytes($json)
    $p['ContentType'] = 'application/json; charset=utf-8'
  }
  if ($OutFile) { $p['OutFile'] = $OutFile; Invoke-WebRequest @p | Out-Null; return $null }
  $r = Invoke-WebRequest @p
  Set-ServerTime $r
  $bytes = $r.RawContentStream.ToArray()
  if ($bytes.Length -eq 0) { return $null }
  $text = [Text.Encoding]::UTF8.GetString($bytes)
  if (-not $text.Trim()) { return $null }
  return ($text | ConvertFrom-Json)
}

function Connect-Cloud {
  $script:Token = $null
  $r = Invoke-Api 'POST' "$($cfg.url)/auth/v1/token?grant_type=password" @{ email = $cfg.email; password = $Password }
  $script:Token = $r.access_token
  $script:TokenTime = Now-Sec
}

function Send-Heartbeat {
  $body = @{ machine = $cfg.machine; last_seen = (Get-Date).ToUniversalTime().ToString('o'); host = $env:COMPUTERNAME; folder = $cfg.folder; version = $Version }
  Invoke-Api 'POST' "$($cfg.url)/rest/v1/machine_status" $body @{ Prefer = 'resolution=merge-duplicates,return=minimal' } | Out-Null
}

function Set-JobStatus($id, [hashtable]$fields) {
  Invoke-Api 'PATCH' "$($cfg.url)/rest/v1/machine_jobs?id=eq.$id" $fields @{ Prefer = 'return=minimal' } | Out-Null
}

function Get-SafeName([string]$name) {
  $n = ($name -replace '[\\/:*?"<>|]', '_').Trim().TrimEnd('.')
  if ($n.Length -gt 150) { $n = $n.Substring(0, 150) }
  if (-not $n) { $n = 'chertezh' }
  return $n
}

function Get-FreePath([string]$dir, [string]$name) {
  $path = Join-Path $dir $name
  if (-not (Test-Path -LiteralPath $path)) { return $path }
  $base = [IO.Path]::GetFileNameWithoutExtension($name)
  $ext = [IO.Path]::GetExtension($name)
  for ($i = 2; $i -lt 1000; $i++) {
    $path = Join-Path $dir "$base ($i)$ext"
    if (-not (Test-Path -LiteralPath $path)) { return $path }
  }
  return (Join-Path $dir ("{0}_{1:HHmmss}{2}" -f $base, (Get-Date), $ext))
}

# --- значок в трее ---
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$tray = New-Object System.Windows.Forms.NotifyIcon
$tray.Icon = [System.Drawing.SystemIcons]::Application
$tray.Text = "МеталлРасчёт: $($cfg.machineName)"
$tray.Visible = $true
$menu = New-Object System.Windows.Forms.ContextMenu
$miFolder = New-Object System.Windows.Forms.MenuItem('Открыть папку чертежей')
$miFolder.add_Click({ Start-Process explorer.exe $cfg.folder })
$miLog = New-Object System.Windows.Forms.MenuItem('Журнал агента')
$miLog.add_Click({ if (Test-Path $LogPath) { Start-Process notepad.exe $LogPath } })
$script:Quit = $false
$miExit = New-Object System.Windows.Forms.MenuItem('Выключить агента')
$miExit.add_Click({ $script:Quit = $true })
[void]$menu.MenuItems.Add($miFolder)
[void]$menu.MenuItems.Add($miLog)
[void]$menu.MenuItems.Add('-')
[void]$menu.MenuItems.Add($miExit)
$tray.ContextMenu = $menu
$tray.add_DoubleClick({ Start-Process explorer.exe $cfg.folder })

function Show-Note([string]$title, [string]$text, [string]$kind = 'Info') {
  if ($cfg.notify -eq $false) { return }
  $tray.BalloonTipIcon = $kind
  $tray.ShowBalloonTip(6000, $title, $text, $kind)
}

function Get-Drawing($job) {
  $dir = $cfg.folder
  if ($cfg.useSubfolders -and $job.subfolder) {
    # «2026-11 Ноябрь/18.11.2026 Заказ» → вложенные папки; «..» и пустые части отбрасываются
    foreach ($part in ($job.subfolder -split '[\\/]')) {
      $t = $part.Trim()
      if ($t -and $t -notmatch '^\.+$') { $dir = Join-Path $dir (Get-SafeName $t) }
    }
  }
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $tmp = Join-Path $env:TEMP ("mr_" + $job.id + ".part")
  $url = "$($cfg.url)/storage/v1/object/authenticated/drawings/$($job.storage_path)"
  Invoke-Api 'GET' $url $null @{} $tmp | Out-Null
  $dest = Get-FreePath $dir (Get-SafeName $job.file_name)
  Move-Item -LiteralPath $tmp -Destination $dest -Force
  Set-JobStatus $job.id @{ status = 'delivered'; delivered_at = (Get-Date).ToUniversalTime().ToString('o'); delivered_to = $dest; error = $null }
  Write-Log "Получен: $dest"
  return $dest
}

# ---------- Самообновление: раз в 6 часов агент проверяет новую версию на сайте и ставит её сам ----------
$DefaultSite = 'https://vladislavgildenberg7774-create.github.io/metallraschet/agent/agent.ps1'
$script:LastUpdateCheck = (Now-Sec) - 6 * 3600 + 60   # первая проверка — через минуту после запуска
# Ставит только файл по https с верной подписью (agent.ps1.sig рядом с agent.ps1); плохие версии пропускает.
function Update-Self {
  $src = if ($cfg.siteUrl) { "$($cfg.siteUrl)" } else { $DefaultSite }
  if ($src -notmatch '^https://') { Write-Log "Обновление отклонено: адрес не https ($src)"; return }
  $nonce = [DateTime]::UtcNow.Ticks
  $r = Invoke-WebRequest -Uri ("{0}?v={1}" -f $src, $nonce) -UseBasicParsing -TimeoutSec 60
  $bytes = $r.RawContentStream.ToArray()
  $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
  if ($text -notmatch "(?m)^\`$Version = '([\d.]+)'" ) { return }
  $new = [version]$Matches[1]
  if ($new -le [version]$Version) { return }
  if ((Get-BadVersions) -contains "$new") { return }
  $sigText = $null
  try {
    $s = Invoke-WebRequest -Uri ("{0}.sig?v={1}" -f $src, $nonce) -UseBasicParsing -TimeoutSec 60
    $sigText = [Text.Encoding]::ASCII.GetString($s.RawContentStream.ToArray())
  } catch { }
  if (-not $sigText) { Write-Log "Обновление $new отклонено: нет подписи"; return }
  if (-not (Test-Signature $bytes $sigText)) { Write-Log "Обновление $new отклонено: подпись не сходится"; return }
  if ($text -notmatch 'МеталлРасчёт — агент станка') { Write-Log 'Обновление отклонено: файл не похож на агента'; return }
  $toks = $null; $errs = $null
  [void][Management.Automation.Language.Parser]::ParseInput($text, [ref]$toks, [ref]$errs)
  if ($errs -and $errs.Count) { Write-Log "Обновление $new отклонено: ошибка в файле"; return }
  Copy-Item -LiteralPath $MePath -Destination "$MePath.bak" -Force
  [IO.File]::WriteAllText($MePath, $text, (New-Object System.Text.UTF8Encoding($true)))
  Save-UpdateState @{ from = $Version; to = "$new"; launched = $false }
  Write-Log "Обновление: $Version → $new, перезапуск"
  $script:Restart = $true
  $script:Quit = $true
}

# ---------- Папка станка с сайта: команды из очереди machine_cmds ----------
$Root = [IO.Path]::GetFullPath($cfg.folder).TrimEnd('\')
function Resolve-In([string]$rel) {
  $rel = "$rel".Trim().TrimStart('\', '/')
  $full = if ($rel) { [IO.Path]::GetFullPath((Join-Path $Root $rel)) } else { $Root }
  $full = $full.TrimEnd('\')
  if ($full -ne $Root -and -not $full.StartsWith($Root + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Путь вне папки чертежей' }
  return $full
}
function Rel-Of([string]$full) { if ($full.Length -le $Root.Length) { return '' } return $full.Substring($Root.Length + 1) }
function Check-Name([string]$n) {
  $n = "$n".Trim()
  if (-not $n -or $n -match '[\\/:*?"<>|]' -or $n -match '^\.+$') { throw 'Недопустимое имя' }
  return $n
}
Add-Type -AssemblyName Microsoft.VisualBasic

function Run-Cmd($c) {
  $a = $c.args
  switch ($c.cmd) {
    'list' {
      $dir = Resolve-In $a.path
      if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw 'Папка не найдена' }
      $items = @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::Hidden) } |
        Sort-Object @{ e = { -not $_.PSIsContainer } }, Name | Select-Object -First 2000 | ForEach-Object {
          @{ name = $_.Name; dir = [bool]$_.PSIsContainer; size = $(if ($_.PSIsContainer) { $null } else { $_.Length }); mtime = $_.LastWriteTime.ToString('dd.MM.yyyy HH:mm') }
        })
      return @{ path = (Rel-Of $dir); entries = $items }
    }
    'download' {
      $f = Resolve-In $a.path
      if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw 'Файл не найден' }
      if ((Get-Item -LiteralPath $f).Length -gt 50MB) { throw 'Файл больше 50 МБ' }
      $dest = "$($a.upload)"
      if ($dest -notmatch '^[0-9a-f-]{36}/[^/]+/_out/[0-9a-f-]{36}\.bin$') { throw 'Неверный путь выгрузки' }
      $headers = @{ apikey = $cfg.key; Authorization = "Bearer $($script:Token)"; 'x-upsert' = 'false' }
      Invoke-WebRequest -Method POST -Uri "$($cfg.url)/storage/v1/object/drawings/$dest" -Headers $headers -InFile $f -ContentType 'application/octet-stream' -UseBasicParsing -TimeoutSec 300 | Out-Null
      return @{ upload = $dest; name = [IO.Path]::GetFileName($f) }
    }
    'delete' {
      $f = Resolve-In $a.path
      if ($f -eq $Root) { throw 'Корневую папку удалять нельзя' }
      if (Test-Path -LiteralPath $f -PathType Container) {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($f, 'OnlyErrorDialogs', 'SendToRecycleBin')
      } elseif (Test-Path -LiteralPath $f -PathType Leaf) {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($f, 'OnlyErrorDialogs', 'SendToRecycleBin')
      } else { throw 'Не найдено' }
      return @{ deleted = (Rel-Of $f) }
    }
    'rename' {
      $f = Resolve-In $a.path
      if ($f -eq $Root) { throw 'Корневую папку переименовать нельзя' }
      $n = Check-Name $a.name
      $to = Join-Path (Split-Path -Parent $f) $n
      if (Test-Path -LiteralPath $to) { throw 'Такое имя уже есть' }
      Rename-Item -LiteralPath $f -NewName $n
      return @{ path = (Rel-Of $to) }
    }
    'move' {
      $f = Resolve-In $a.path
      if ($f -eq $Root) { throw 'Корневую папку перемещать нельзя' }
      $toDir = Resolve-In $a.to
      if (-not (Test-Path -LiteralPath $toDir -PathType Container)) { throw 'Папка назначения не найдена' }
      if ($toDir.StartsWith($f + '\', [StringComparison]::OrdinalIgnoreCase) -or $toDir -eq $f) { throw 'Нельзя переместить папку в саму себя' }
      $to = Join-Path $toDir (Split-Path -Leaf $f)
      if (Test-Path -LiteralPath $to) { throw 'Там уже есть файл с таким именем' }
      Move-Item -LiteralPath $f -Destination $to
      return @{ path = (Rel-Of $to) }
    }
    'put' {
      # файл с сайта → в открытую папку станка (сайт кладёт его во временное <фирма>/<станок>/_in/<id>.bin)
      $dir = Resolve-In $a.path
      if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw 'Папка не найдена' }
      $src = "$($a.from)"
      if ($src -notmatch '^[0-9a-f-]{36}/[^/]+/_in/[0-9a-f-]{36}\.bin$') { throw 'Неверный путь файла' }
      $n = Get-SafeName (Check-Name $a.name)
      $tmp = Join-Path $env:TEMP ("mr_put_" + $c.id + ".part")
      Invoke-Api 'GET' "$($cfg.url)/storage/v1/object/authenticated/drawings/$src" $null @{} $tmp | Out-Null
      $dest = Get-FreePath $dir $n
      Move-Item -LiteralPath $tmp -Destination $dest -Force
      return @{ path = (Rel-Of $dest); name = [IO.Path]::GetFileName($dest) }
    }
    'mkdir' {
      $parent = Resolve-In $a.path
      $n = Check-Name $a.name
      $to = Join-Path $parent $n
      New-Item -ItemType Directory -Force -Path $to | Out-Null
      return @{ path = (Rel-Of $to) }
    }
    default { throw "Неизвестная команда $($c.cmd)" }
  }
}

function Process-Cmds {
  $q = "$($cfg.url)/rest/v1/machine_cmds?select=*&machine=eq.$($cfg.machine)&status=eq.queued&order=created_at.asc&limit=10"
  $list = @()
  try { $list = @(Invoke-Api 'GET' $q) } catch {
    $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
    if ($code -eq 404 -or $code -eq 400) { return }   # в облаке ещё нет таблицы команд
    throw
  }
  foreach ($c in $list) {
    if (-not $c) { continue }
    # старая команда (станок был не в сети) не выполняется: сотрудник мог уже передумать, а удаление необратимо
    $age = $null
    try { $age = Get-CmdAgeSec $c } catch { }
    if ($null -ne $age -and $age -gt $CmdMaxAgeSec) {
      try { Invoke-Api 'PATCH' "$($cfg.url)/rest/v1/machine_cmds?id=eq.$($c.id)" @{ status = 'error'; error = 'Команда просрочена: станок был не в сети. Повторите её.' } @{ Prefer = 'return=minimal' } | Out-Null } catch { }
      Write-Log "Команда просрочена, не выполнена: $($c.cmd) $($c.args.path) ($($c.created_by))"
      continue
    }
    try {
      $res = Run-Cmd $c
      Invoke-Api 'PATCH' "$($cfg.url)/rest/v1/machine_cmds?id=eq.$($c.id)" @{ status = 'done'; result = $res; error = $null } @{ Prefer = 'return=minimal' } | Out-Null
      if ($c.cmd -ne 'list') { Write-Log "Команда с сайта: $($c.cmd) $($c.args.path) ($($c.created_by))" }
    } catch {
      $msg = "$($_.Exception.Message)"
      try { Invoke-Api 'PATCH' "$($cfg.url)/rest/v1/machine_cmds?id=eq.$($c.id)" @{ status = 'error'; error = $msg } @{ Prefer = 'return=minimal' } | Out-Null } catch { }
    }
  }
}

function Wait-Seconds([int]$sec) {
  $until = (Now-Sec) + $sec
  while ((Now-Sec) -lt $until -and -not $script:Quit) {
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 200
  }
}

Write-Log "Агент $Version запущен: станок $($cfg.machine) ($($cfg.machineName)), папка $($cfg.folder)"
New-Item -ItemType Directory -Force -Path $cfg.folder | Out-Null
$wasOffline = $false

while (-not $script:Quit) {
  try {
    if (-not $script:Token -or ((Now-Sec) - $script:TokenTime) -gt 45 * 60) { Connect-Cloud }
    if (((Now-Sec) - $script:LastBeat) -ge 30) { Send-Heartbeat; $script:LastBeat = Now-Sec }
    if ($wasOffline) { Write-Log 'Связь восстановлена'; $tray.Text = "МеталлРасчёт: $($cfg.machineName)"; $wasOffline = $false }
    Process-Cmds
    if ($script:UpdatePending -and (Now-Sec) -ge 120) {
      Remove-Item -LiteralPath $UpdateStatePath -Force -ErrorAction SilentlyContinue
      $script:UpdatePending = $false
      Write-Log "Версия $Version работает 2 минуты — обновление закреплено"
    }
    if (((Now-Sec) - $script:LastUpdateCheck) -ge 6 * 3600) {
      $script:LastUpdateCheck = Now-Sec
      try { Update-Self } catch { Write-Log "Проверка обновления не удалась: $($_.Exception.Message)" }
      if ($script:Quit) { break }
    }
    if (((Now-Sec) - $script:LastJobs) -lt $Interval) { Wait-Seconds 3; continue }
    $script:LastJobs = Now-Sec
    $q = "$($cfg.url)/rest/v1/machine_jobs?select=*&machine=eq.$($cfg.machine)&status=eq.queued&order=created_at.asc&limit=20"
    $jobs = @(Invoke-Api 'GET' $q)
    $got = @()
    foreach ($j in $jobs) {
      if (-not $j) { continue }
      try {
        $got += [IO.Path]::GetFileName((Get-Drawing $j))
        $script:Fails.Remove($j.id)
      } catch {
        $n = 1 + [int]$script:Fails[$j.id]
        $script:Fails[$j.id] = $n
        Write-Log "Не удалось получить $($j.file_name) (попытка $n): $($_.Exception.Message)"
        if ($n -ge 3) {
          try { Set-JobStatus $j.id @{ status = 'error'; error = "$($_.Exception.Message)" } } catch { }
          $script:Fails.Remove($j.id)
        }
      }
    }
    if ($got.Count -eq 1) { Show-Note "Новый чертёж — $($cfg.machineName)" $got[0] }
    elseif ($got.Count -gt 1) { Show-Note "Новые чертежи — $($cfg.machineName)" ("{0} файл.: {1}" -f $got.Count, ($got -join ', ')) }
  } catch {
    $code = $null
    try { $code = [int]$_.Exception.Response.StatusCode } catch { }
    if ($code -eq 401 -or $code -eq 403) { $script:Token = $null }
    if ($code -eq 400 -and -not $script:Token) { Write-Log 'Неверный пароль агента — переустановите агента с правильным паролем.' }
    if (-not $wasOffline) { Write-Log "Нет связи с облаком: $($_.Exception.Message)"; $tray.Text = "МеталлРасчёт: нет связи"; $wasOffline = $true }
    Wait-Seconds 20
  }
  Wait-Seconds 3
}

$tray.Visible = $false
$tray.Dispose()
# выключили вручную до конца 2 минут — это не падение: следующий запуск снова получит 2 минуты на проверку
if ($script:UpdatePending -and -not $script:Restart) { Save-UpdateState @{ from = "$((Get-UpdateState).from)"; to = $Version; launched = $false } }
$mutex.ReleaseMutex()
if ($script:Restart) {
  # запускаем новую версию тем же способом, что и автозагрузка (скрытое окно)
  Start-AgentCopy
} else {
  Write-Log 'Агент выключен'
}
