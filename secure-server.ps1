<#
.SYNOPSIS
  Защита нового VPS одной командой: SSH-ключ, вход только по ключу, файрвол
  (открыт только SSH), fail2ban, автообновления. По желанию — Claude Code и
  VPN Xray (два профиля: Reality и XHTTP) со ссылками для приложений.

.DESCRIPTION
  Запуск на любом компьютере с Windows — в PowerShell:

    irm https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/secure-server.ps1 | iex

  Скрипт спросит адрес сервера, порт и имя. Пароль от хостинга вводится
  ОДИН раз — когда его попросит ssh; он нигде не сохраняется. Дальше всё
  работает по ключу.

  Без вопросов (все параметры сразу):
    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/secure-server.ps1))) -Server 203.0.113.10 -Name client1 -NewPort 5322 -ExtraPorts 80,443 -InstallClaude -Vpn -Yes
#>
[CmdletBinding()]
param(
    [string]$Server,
    [int]$Port = 22,
    [string]$User = 'root',
    [string]$Name,
    [int]$NewPort = 0,
    [string[]]$ExtraPorts = @(),
    [switch]$InstallClaude,
    [switch]$Vpn,
    [int]$VpnPort = 443,
    [string]$VpnSni = 'j.sni-644-default.ssl.fastly.net',
    [switch]$Yes,
    [string]$KeyPath,
    [string]$SshDir,
    [string]$ScriptDir
)

$RepoRaw = 'https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main'
$VpsReServer = '^[A-Za-z0-9][A-Za-z0-9.:\-]*$'
$VpsReName = '^[A-Za-z0-9][A-Za-z0-9._-]*$'
$VpsReUser = '^[a-z_][a-z0-9_.-]*$'
$VpsReExtra = '^\d{1,5}(:\d{1,5})?(/(tcp|udp))?$'
$VpsReSni = '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'

# Что спрашивать: всё, что не передано параметрами (и если не -Yes)
$VpsAsk = @{}
foreach ($k in @('Server', 'Port', 'User', 'Name', 'NewPort', 'ExtraPorts', 'InstallClaude', 'Vpn')) {
    $VpsAsk[$k] = (-not $Yes) -and -not ($PSBoundParameters -and $PSBoundParameters.ContainsKey($k))
}

# ------------------------------- вывод ---------------------------------------
function Write-VpsStep { param([string]$Text) Write-Host "[setup] $Text" -ForegroundColor Cyan }
function Write-VpsOk   { param([string]$Text) Write-Host "[ok] $Text" -ForegroundColor Green }
function Write-VpsWarn { param([string]$Text) Write-Host "[warn] $Text" -ForegroundColor Yellow }

# ------------------------------- ввод ----------------------------------------
function Read-VpsValue {
    param([string]$Prompt, [string]$Default, [scriptblock]$Check, [string]$Hint, [switch]$AllowEmpty)
    for ($i = 0; $i -lt 5; $i++) {
        $label = if ($Default) { "$Prompt [$Default]" } else { $Prompt }
        $v = Read-Host $label
        if ($null -eq $v) { $v = '' }
        $v = $v.Trim()
        if (-not $v) { $v = $Default }
        if (-not $v) {
            if ($AllowEmpty) { return '' }
            Write-VpsWarn 'Значение обязательно'
            continue
        }
        if (-not $Check -or (& $Check $v)) { return $v }
        Write-VpsWarn $Hint
    }
    throw "Не получено корректное значение: $Prompt"
}

function Confirm-Vps {
    param([string]$Question, [bool]$DefaultYes = $true)
    $suffix = if ($DefaultYes) { '[Y/n]' } else { '[y/N]' }
    $a = Read-Host "$Question $suffix"
    if ($null -eq $a) { $a = '' }
    $a = $a.Trim()
    if (-not $a) { return $DefaultYes }
    return [bool]($a -match '^(y|yes|д|да)$')
}

function Test-VpsPortNumber {
    param($Value)
    $n = 0
    return ([int]::TryParse("$Value", [ref]$n) -and $n -ge 1 -and $n -le 65535)
}

function Split-VpsPorts {
    param([string[]]$Items)
    return @($Items | ForEach-Object { "$_" -split '[,;\s]+' } | Where-Object { $_ })
}

function Test-VpsExtraPorts {
    param([string[]]$Items)
    foreach ($e in $Items) {
        if ($e -notmatch $VpsReExtra) { return $false }
        $lo = [int]($e -replace '[:/].*$', '')
        if ($lo -lt 1 -or $lo -gt 65535) { return $false }
        if ($e -match ':(\d+)') {
            $hi = [int]$Matches[1]
            if ($hi -le $lo -or $hi -gt 65535 -or $e -notmatch '/(tcp|udp)$') { return $false }
        }
    }
    return $true
}

# Есть ли в ~/.ssh/config чужая (не наша) запись Host с таким именем
function Test-VpsForeignHost {
    param([string]$HostAlias)
    $p = Join-Path $SshDir 'config'
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    $t = [IO.File]::ReadAllText($p)
    if ($t -match ('(?m)^' + [regex]::Escape("# >>> $HostAlias (secure-server) >>>"))) { return $false }
    return [bool]($t -match ('(?mi)^[ \t]*Host[ \t]+([^\r\n]*[ \t])?' + [regex]::Escape($HostAlias) + '([ \t]|\r?$)'))
}

# ------------------------------- ssh -----------------------------------------
function Resolve-VpsTool {
    param([string]$Tool)
    if ($env:WINDIR) {
        $p = Join-Path $env:WINDIR "System32\OpenSSH\$Tool.exe"
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $c = Get-Command $Tool -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    throw "Не найден $Tool. Установите «Клиент OpenSSH»: Параметры → Система → Дополнительные компоненты."
}

function Invoke-VpsCapture {
    param([string]$Exe, [string[]]$ArgList)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @ArgList 2>&1 | ForEach-Object { "$_" }
        return [pscustomobject]@{ Code = $LASTEXITCODE; Text = (@($out) -join "`n") }
    } finally { $ErrorActionPreference = $prev }
}

function Invoke-VpsLive {
    param([string]$Exe, [string[]]$ArgList)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $Exe @ArgList 2>&1 | ForEach-Object { Write-Host "  $_" }
        return $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
}

function Get-VpsSshArgs {
    param([int]$P, [switch]$Password)
    $a = @('-n', '-F', 'none', '-p', "$P",
        '-o', 'StrictHostKeyChecking=accept-new', '-o', 'ConnectTimeout=15',
        '-o', 'ServerAliveInterval=30', '-o', 'LogLevel=ERROR')
    if ($VpsKnownHostsOpt) { $a += @('-o', $VpsKnownHostsOpt) }
    if ($Password) {
        $a += @('-o', 'PubkeyAuthentication=no', '-o', 'PreferredAuthentications=password,keyboard-interactive',
            '-o', 'NumberOfPasswordPrompts=3')
    } else {
        $a += @('-i', $KeyPath, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes')
    }
    return $a
}

function Test-VpsKeyLogin {
    param([int]$P)
    $r = Invoke-VpsCapture $VpsSsh ((Get-VpsSshArgs -P $P) + @($VpsTarget, 'echo VPS_KEY_OK'))
    return ($r.Code -eq 0 -and $r.Text -match 'VPS_KEY_OK')
}

# Отвечает ли SSH на порту (без входа): ok | hostkey (ключ сервера изменился) | down
function Get-VpsSshState {
    param([int]$P)
    $r = Invoke-VpsCapture $VpsSsh ((Get-VpsSshArgs -P $P) + @('-o', 'PreferredAuthentications=none', $VpsTarget, 'true'))
    $state = 'down'
    if ($r.Text -match 'REMOTE HOST IDENTIFICATION HAS CHANGED|Host key verification failed') { $state = 'hostkey' }
    elseif ($r.Code -eq 0 -or $r.Text -match 'Permission denied|No more authentication methods') { $state = 'ok' }
    return [pscustomobject]@{ State = $state; Text = $r.Text }
}

function Protect-VpsKeyFile {
    param([string]$Path)
    if ($env:OS -ne 'Windows_NT') { return }
    $who = if ($env:USERDOMAIN) { "$env:USERDOMAIN\$env:USERNAME" } else { $env:USERNAME }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $null = & icacls $Path /inheritance:r /grant:r "${who}:F" 2>&1 } finally { $ErrorActionPreference = $prev }
}

# ============================== основной сценарий ============================
$VpsPrevEncoding = $null
$VpsTempDir = $null
try {
    $VpsPrevEncoding = [Console]::OutputEncoding
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
} catch { $VpsPrevEncoding = $null }

try {
    $VpsSsh = Resolve-VpsTool 'ssh'
    $VpsKeygen = Resolve-VpsTool 'ssh-keygen'

    if (-not $SshDir) { $SshDir = Join-Path $HOME '.ssh' }
    $VpsDefaultSshDir = (Join-Path $HOME '.ssh')
    $VpsKnownHostsOpt = $null
    if ($SshDir -ne $VpsDefaultSshDir) {
        if ($SshDir -match '\s') { throw '-SshDir не должен содержать пробелов' }
        $VpsKnownHostsOpt = 'UserKnownHostsFile=' + ((Join-Path $SshDir 'known_hosts') -replace '\\', '/')
    }
    if (-not (Test-Path -LiteralPath $SshDir)) { New-Item -ItemType Directory -Path $SshDir -ErrorAction Stop | Out-Null }

    Write-Host ''
    Write-Host '=== Защита сервера: SSH-ключ, вход только по ключу, файрвол ===' -ForegroundColor Cyan
    Write-Host 'Понадобятся IP сервера и пароль root из письма хостинга.'
    Write-Host ''

    # ---------- данные для подключения ----------
    if ($VpsAsk['Server']) {
        $Server = Read-VpsValue 'IP или домен сервера' '' { param($x) $x -match $VpsReServer } 'Пример: 203.0.113.10'
    }
    if (-not $Server -or $Server -notmatch $VpsReServer) { throw 'Не указан или неверный адрес сервера (-Server)' }
    if ($VpsAsk['Port']) {
        $Port = [int](Read-VpsValue 'SSH-порт' "$Port" { param($x) Test-VpsPortNumber $x } 'Порт — число от 1 до 65535')
    }
    if (-not (Test-VpsPortNumber $Port)) { throw "Неверный порт: $Port" }
    if ($VpsAsk['User']) {
        $User = Read-VpsValue 'Пользователь' $User { param($x) $x -match $VpsReUser } 'Например: root'
    }
    if ($User -notmatch $VpsReUser) { throw "Неверное имя пользователя: $User" }
    if (-not $Name) { $Name = 'vps-' + (($Server -replace '[^A-Za-z0-9]+', '-').Trim('-')) }
    if ($VpsAsk['Name']) {
        $Name = Read-VpsValue 'Короткое имя сервера (потом: ssh ИМЯ)' $Name {
            param($x) ($x -match $VpsReName) -and -not (Test-VpsForeignHost $x)
        } 'Латиница, цифры, точка, дефис; имя не должно быть занято в ~/.ssh/config'
    }
    if ($Name -notmatch $VpsReName) { throw "Неверное имя: $Name" }
    if ($VpsAsk['NewPort']) {
        $NewPort = [int](Read-VpsValue "SSH-порт после настройки (Enter — оставить $Port, или другой, например 5322)" "$Port" {
                param($x) Test-VpsPortNumber $x } 'Порт — число от 1 до 65535')
    }
    $TargetPort = if ($NewPort -gt 0) { $NewPort } else { $Port }
    if (-not (Test-VpsPortNumber $TargetPort)) { throw "Неверный порт: $TargetPort" }
    if ($VpsAsk['ExtraPorts']) {
        $ans = Read-VpsValue 'Открыть ещё порты? Через запятую, например 80,443 (Enter — только SSH)' '' {
            param($x) Test-VpsExtraPorts (Split-VpsPorts @($x)) } 'Примеры: 80,443 или 51820/udp' -AllowEmpty
        $ExtraPorts = Split-VpsPorts @($ans)
    } else {
        $ExtraPorts = Split-VpsPorts $ExtraPorts
    }
    if (-not (Test-VpsExtraPorts $ExtraPorts)) { throw "Неверные дополнительные порты: $($ExtraPorts -join ',')" }
    if ($VpsAsk['InstallClaude']) {
        $InstallClaude = [switch](Confirm-Vps 'Установить Claude Code на сервер?' $true)
    }
    if ($VpsAsk['Vpn']) {
        $Vpn = [switch](Confirm-Vps 'Поднять VPN (Xray: Reality + XHTTP) и выдать ссылки для приложения?' $true)
    }
    if ($Vpn) {
        if (-not (Test-VpsPortNumber $VpnPort)) { throw "Неверный порт VPN: $VpnPort" }
        if ($VpnSni -notmatch $VpsReSni) { throw "Неверный SNI: $VpnSni" }
        if ($VpnPort -eq $TargetPort) { throw "SSH и VPN не могут работать на одном порту ($VpnPort) — выберите другой SSH-порт." }
        if (-not ($ExtraPorts | Where-Object { $_ -eq "$VpnPort" -or $_ -eq "$VpnPort/tcp" })) { $ExtraPorts = @($ExtraPorts) + "$VpnPort/tcp" }
    }

    if (-not $KeyPath) { $KeyPath = Join-Path $SshDir $Name }
    $PubPath = "$KeyPath.pub"
    $VpsTarget = "$User@$Server"

    Write-Host ''
    Write-Host "Сервер:          $VpsTarget, порт $Port"
    Write-Host "Имя:             $Name   (подключение потом: ssh $Name)"
    Write-Host ("Ключ:            $KeyPath " + $(if (Test-Path -LiteralPath $KeyPath) { '(уже есть)' } else { '(будет создан)' }))
    Write-Host ("SSH-порт:        " + $(if ($TargetPort -ne $Port) { "$Port → $TargetPort" } else { "$Port (без изменений)" }))
    Write-Host ("Открыто снаружи: только SSH" + $(if ($ExtraPorts.Count) { ' + ' + ($ExtraPorts -join ', ') } else { '' }))
    Write-Host 'Вход по паролю:  будет отключён'
    Write-Host ("Claude Code:     " + $(if ($InstallClaude) { 'установить' } else { 'не ставить' }))
    Write-Host ("VPN (Xray):      " + $(if ($Vpn) { "Reality + XHTTP, порт $VpnPort/tcp, маскировка под $VpnSni" } else { 'не ставить' }))
    Write-Host ''
    if (-not $Yes -and -not (Confirm-Vps 'Начать?' $true)) { Write-VpsWarn 'Отменено.'; return }

    # ---------- серверные скрипты: берём рядом или скачиваем, на сервер — через scp ----------
    $VpsFiles = @('harden-server.sh')
    if ($Vpn) { $VpsFiles += 'setup-xray.sh' }
    if (-not $ScriptDir -and $PSCommandPath -and (Split-Path -Leaf $PSCommandPath) -eq 'secure-server.ps1') {
        $local = Split-Path -Parent $PSCommandPath
        if (Test-Path -LiteralPath (Join-Path $local 'harden-server.sh')) { $ScriptDir = $local }
    }
    if (-not $ScriptDir) {
        Write-VpsStep 'Скачиваю серверные скрипты с GitHub...'
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        $VpsTempDir = Join-Path ([IO.Path]::GetTempPath()) "vps-setup-$PID"
        New-Item -ItemType Directory -Force -Path $VpsTempDir -ErrorAction Stop | Out-Null
        foreach ($f in $VpsFiles) {
            try {
                Invoke-WebRequest -UseBasicParsing -Uri "$RepoRaw/$f" -OutFile (Join-Path $VpsTempDir $f) -ErrorAction Stop
            } catch { throw "Не удалось скачать $RepoRaw/$f : $($_.Exception.Message)" }
        }
        $ScriptDir = $VpsTempDir
    }
    $VpsLocalFiles = @($VpsFiles | ForEach-Object { Join-Path $ScriptDir $_ })
    foreach ($f in $VpsLocalFiles) { if (-not (Test-Path -LiteralPath $f)) { throw "Нет файла $f" } }
    $VpsRemoteFiles = ($VpsFiles | ForEach-Object { "~/$_" }) -join ' '

    # ---------- доступность ----------
    Write-VpsStep "Подключаюсь к $Server..."
    $st = Get-VpsSshState $Port
    if ($st.State -eq 'down' -and $TargetPort -ne $Port) {
        $st2 = Get-VpsSshState $TargetPort
        if ($st2.State -ne 'down') {
            Write-VpsWarn "Порт $Port не отвечает, а $TargetPort отвечает — похоже, порт уже сменён. Продолжаю через $TargetPort."
            $Port = $TargetPort
            $st = $st2
        }
    }
    if ($st.State -eq 'down') {
        throw "SSH на ${Server}:$Port не отвечает. Проверьте IP, порт и что сервер запущен.`n$($st.Text)"
    }
    if ($st.State -eq 'hostkey') {
        $hk = if ($Port -eq 22) { $Server } else { "[$Server]:$Port" }
        $kh = Join-Path $SshDir 'known_hosts'
        Write-VpsWarn "Ключ сервера $hk отличается от сохранённого ранее. Так бывает после переустановки сервера — или если соединение кто-то перехватывает."
        if ($Yes -or -not (Confirm-Vps 'Сервер переустанавливали? Удалить старый ключ сервера и продолжить?' $false)) {
            throw "Остановлено. Если сервер переустанавливали, удалите старый ключ: ssh-keygen -R `"$hk`""
        }
        $null = Invoke-VpsCapture $VpsKeygen @('-R', $hk, '-f', $kh)
        if ((Get-VpsSshState $Port).State -ne 'ok') { throw 'Не удалось подключиться и после удаления старого ключа сервера.' }
        Write-VpsOk 'Старый ключ сервера удалён'
    }

    # ---------- ключ ----------
    if (Test-Path -LiteralPath $KeyPath) {
        Write-VpsOk "Использую существующий ключ $KeyPath"
    } else {
        Write-VpsStep "Создаю SSH-ключ $KeyPath"
        if (Test-Path -LiteralPath $PubPath) { Move-Item -LiteralPath $PubPath -Destination "$PubPath.old" -Force -ErrorAction Stop }
        # пустая парольная фраза: в Windows PowerShell 5.1 пустой аргумент передаётся как '""'
        $pnap = Get-Variable -Name PSNativeCommandArgumentPassing -ValueOnly -ErrorAction SilentlyContinue
        $emptyPass = if ($pnap -and "$pnap" -ne 'Legacy') { '' } else { '""' }
        $r = Invoke-VpsCapture $VpsKeygen @('-q', '-t', 'ed25519', '-N', $emptyPass, '-C', $Name, '-f', $KeyPath)
        if ($r.Code -ne 0 -or -not (Test-Path -LiteralPath $KeyPath)) { throw "Не удалось создать ключ: $($r.Text)" }
        Protect-VpsKeyFile $KeyPath
        Write-VpsOk 'Ключ создан'
    }
    if (-not (Test-Path -LiteralPath $PubPath)) {
        $r = Invoke-VpsCapture $VpsKeygen @('-y', '-f', $KeyPath)
        if ($r.Code -ne 0) { throw "Не удалось получить публичный ключ: $($r.Text)" }
        [IO.File]::WriteAllText($PubPath, "$($r.Text.Trim()) $Name`n", (New-Object System.Text.UTF8Encoding $false))
    }
    $parts = (Get-Content -LiteralPath $PubPath -Raw -ErrorAction Stop).Trim() -split '\s+'
    if ($parts.Count -lt 2 -or $parts[1] -notmatch '^AAAA[A-Za-z0-9+/=]+$' -or
        $parts[0] -notmatch '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp\d+|sk-[A-Za-z0-9@.-]+)$') {
        throw "Не похоже на публичный SSH-ключ: $PubPath"
    }
    $KeyB64 = $parts[1]
    $KeyLine = "$($parts[0]) $KeyB64 $Name"

    # ---------- ключ на сервер (пароль — один раз) ----------
    Write-VpsStep "Проверяю вход по ключу на $VpsTarget..."
    if (Test-VpsKeyLogin $Port) {
        Write-VpsOk 'Ключ уже работает — пароль не нужен'
    } else {
        Write-VpsStep 'Добавляю ключ на сервер.'
        Write-Host "  Введите пароль $User из письма хостинга (при вводе символы не видны — это нормально):" -ForegroundColor Yellow
        $install = "umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys; grep -qF '$KeyB64' ~/.ssh/authorized_keys || echo '$KeyLine' >> ~/.ssh/authorized_keys; chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys; echo VPS_KEY_INSTALLED"
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $out = & $VpsSsh @((Get-VpsSshArgs -P $Port -Password) + @($VpsTarget, $install)) } finally { $ErrorActionPreference = $prev }
        if (-not (@($out) -match 'VPS_KEY_INSTALLED')) {
            throw ("Не удалось добавить ключ. Возможные причины:`n" +
                "  • неверный пароль;`n" +
                "  • хостинг требует сменить пароль при первом входе — зайдите один раз вручную (ssh -p $Port $VpsTarget), смените пароль и запустите скрипт снова;`n" +
                "  • хостинг запретил вход по паролю — добавьте ключ через панель хостинга, содержимое файла: $PubPath")
        }
        if (-not (Test-VpsKeyLogin $Port)) { throw 'Ключ добавлен, но вход по нему не работает. Проверьте права на ~/.ssh на сервере.' }
        Write-VpsOk 'Ключ добавлен, вход по ключу работает'
    }

    # ---------- скрипт защиты на сервер ----------
    # не root: нужен sudo без пароля; SSH_CONNECTION передаём, чтобы скрипт видел порт подключения
    $sudo = if ($User -eq 'root') { '' } else { 'sudo -n --preserve-env=SSH_CONNECTION ' }
    $scp = Resolve-VpsTool 'scp'
    $dest = if ($Server -match ':') { "$User@[$Server]:" } else { "${VpsTarget}:" }
    $scpArgs = @('-q', '-F', 'none', '-P', "$Port", '-i', $KeyPath, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes',
        '-o', 'StrictHostKeyChecking=accept-new', '-o', 'LogLevel=ERROR')
    if ($VpsKnownHostsOpt) { $scpArgs += @('-o', $VpsKnownHostsOpt) }
    $r = Invoke-VpsCapture $scp ($scpArgs + $VpsLocalFiles + @($dest))
    if ($r.Code -ne 0) { throw "Не удалось загрузить скрипты на сервер: $($r.Text)" }
    $hArgs = "--ssh-port $TargetPort"
    if ($ExtraPorts.Count) { $hArgs += ' --extra-ports ' + ($ExtraPorts -join ',') }

    Write-VpsStep 'Проверяю сервер и составляю план...'
    $plan = Invoke-VpsCapture $VpsSsh ((Get-VpsSshArgs -P $Port) + @($VpsTarget, "sed -i 's/\r$//' $VpsRemoteFiles && ${sudo}bash ~/harden-server.sh --plan $hArgs"))
    $planLines = @($plan.Text -split "`n")
    $planLines | Where-Object { $_ -notmatch '^HARDEN_PLAN ' -and $_.Trim() } | ForEach-Object { Write-Host "  $_" }
    $marker = $planLines | Where-Object { $_ -match '^HARDEN_PLAN ' } | Select-Object -Last 1
    if ($plan.Text -match 'sudo: .*password') { throw "Пользователю $User нужен sudo без пароля. Проще всего запустить скрипт от root." }
    if ($plan.Code -ne 0 -or -not $marker) { throw "Проверка на сервере не прошла (код $($plan.Code)) — подробности выше." }
    if ($marker -match 'keys=0') { throw 'На сервере не найден SSH-ключ — защита не применена.' }
    if ($marker -match 'busy=1') { throw "Порт $TargetPort на сервере занят другой программой — выберите другой SSH-порт." }
    $blocked = 0
    if ($marker -match 'blocked=(\d+)') { $blocked = [int]$Matches[1] }
    if ($blocked -gt 0 -and -not $Yes) {
        if (-not (Confirm-Vps 'Службы из списка выше станут недоступны из интернета. Продолжить?' $false)) {
            Write-VpsWarn 'Отменено. Ключ на сервер добавлен, остальное не менялось.'
            return
        }
    }

    # ---------- защита ----------
    Write-VpsStep 'Применяю защиту (обновление пакетов может занять несколько минут)...'
    $hadWarnings = $false
    $code = Invoke-VpsLive $VpsSsh ((Get-VpsSshArgs -P $Port) + @($VpsTarget, "${sudo}bash ~/harden-server.sh --yes $hArgs"))
    if ($code -ne 0 -and $code -ne 10) { throw "Настройка на сервере завершилась с ошибкой (код $code) — подробности выше." }
    if ($code -eq 10) { $hadWarnings = $true }

    # ---------- смена порта: проверяем новый, потом закрываем старый ----------
    $FinalPort = $Port
    if ($TargetPort -ne $Port) {
        Write-VpsStep "Проверяю вход через новый порт $TargetPort..."
        if (Test-VpsKeyLogin $TargetPort) {
            $code2 = Invoke-VpsLive $VpsSsh ((Get-VpsSshArgs -P $TargetPort) + @($VpsTarget, "${sudo}bash ~/harden-server.sh --yes --finalize $hArgs"))
            if ($code2 -ne 0 -and $code2 -ne 10) { throw "Не удалось закрыть старый порт (код $code2). Сервер доступен по портам $Port и $TargetPort." }
            if ($code2 -eq 10) { $hadWarnings = $true }
            $FinalPort = $TargetPort
            Write-VpsOk "SSH переехал на порт $TargetPort, порт $Port закрыт"
        } else {
            $hadWarnings = $true
            Write-VpsWarn "Новый порт $TargetPort недоступен снаружи — скорее всего, его блокирует файрвол в панели хостинга. Порт $Port оставлен открытым. Откройте $TargetPort в панели и запустите скрипт ещё раз с теми же ответами."
        }
    }

    # ---------- проверка: пароль больше не принимается ----------
    Write-VpsStep 'Проверяю, что вход по паролю отключён...'
    $pw = Invoke-VpsCapture $VpsSsh ((Get-VpsSshArgs -P $FinalPort -Password) + @('-o', 'BatchMode=yes', $VpsTarget, 'true'))
    if ($pw.Text -match 'Permission denied \(([^)]*)\)') {
        $methods = $Matches[1]
        if ($methods -match 'password|keyboard-interactive') {
            $hadWarnings = $true
            Write-VpsWarn "Сервер всё ещё предлагает вход по паролю ($methods)!"
        } else {
            Write-VpsOk "Вход по паролю отключён (сервер принимает только: $methods)"
        }
    } else {
        $hadWarnings = $true
        Write-VpsWarn "Не удалось проверить отключение паролей: $($pw.Text)"
    }

    # ---------- VPN ----------
    $vpnLinks = @()
    $vpnFile = $null
    $incyLink = $null
    if ($Vpn) {
        Write-VpsStep 'Поднимаю VPN (Xray: Reality + XHTTP)...'
        $xa = "--port $VpnPort --sni $VpnSni --name $Name --host $Server"
        $xr = Invoke-VpsCapture $VpsSsh ((Get-VpsSshArgs -P $FinalPort) + @($VpsTarget, "${sudo}bash ~/setup-xray.sh $xa"))
        $xr.Text -split "`n" | ForEach-Object { Write-Host "  $_" }
        $vpnLinks = @($xr.Text -split "`n" | Where-Object { $_ -match '^vless://' } | ForEach-Object { $_.Trim() })
        $incyLink = $xr.Text -split "`n" | Where-Object { $_ -match '^incy://' } | ForEach-Object { $_.Trim() } | Select-Object -First 1
        if ($xr.Code -ne 0 -or $vpnLinks.Count -lt 2) {
            $hadWarnings = $true
            Write-VpsWarn "VPN настроить не удалось (код $($xr.Code)) — подробности выше."
        } else {
            $vpnFile = Join-Path $SshDir "$Name-vpn.txt"
            $vpnText = "VPN $Name ($Server)`r`n`r`nПрофиль 1 — Reality (основной):`r`n$($vpnLinks[0])`r`n`r`n" +
                "Профиль 2 — XHTTP (запасной):`r`n$($vpnLinks[1])`r`n"
            if ($incyLink) {
                $vpnText += "`r`nМаршрутизация для INCY (сайты РФ напрямую, остальное через VPN):`r`n$incyLink`r`n"
            }
            [IO.File]::WriteAllText($vpnFile, $vpnText, (New-Object System.Text.UTF8Encoding $true))
            Write-VpsOk "Ссылки VPN сохранены в $vpnFile"
        }
    }

    # ---------- запись в ~/.ssh/config ----------
    $cfgPath = Join-Path $SshDir 'config'
    if ((Split-Path -Parent $KeyPath) -eq $VpsDefaultSshDir) { $idFile = '~/.ssh/' + (Split-Path -Leaf $KeyPath) }
    else { $idFile = $KeyPath -replace '\\', '/' }
    if ($idFile -match '\s') { $idFile = '"' + $idFile + '"' }
    $begin = "# >>> $Name (secure-server) >>>"
    $end = "# <<< $Name <<<"
    $block = @($begin, "Host $Name", "    HostName $Server", "    User $User", "    Port $FinalPort",
        "    IdentityFile $idFile", '    IdentitiesOnly yes', '    ServerAliveInterval 60', $end) -join "`n"
    $cfg = if (Test-Path -LiteralPath $cfgPath) { [IO.File]::ReadAllText($cfgPath) } else { '' }
    $re = '(?ms)^' + [regex]::Escape($begin) + '.*?^' + [regex]::Escape($end) + '[^\n]*(\n|$)'
    $cfgState = $null
    if ($cfg -match $re) {
        $cfg = [regex]::Replace($cfg, $re, { param($m) $block + "`n" })
        $cfgState = 'обновлена'
    } elseif (Test-VpsForeignHost $Name) {
        Write-VpsWarn "В $cfgPath уже есть Host $Name (не от этого скрипта) — не трогаю."
    } else {
        if ($cfg -and -not $cfg.EndsWith("`n")) { $cfg += "`n" }
        if ($cfg) { $cfg += "`n" }
        $cfg += $block + "`n"
        $cfgState = 'добавлена'
    }
    if ($cfgState) {
        [IO.File]::WriteAllText($cfgPath, $cfg, (New-Object System.Text.UTF8Encoding $false))
        Write-VpsOk "Запись Host $Name $cfgState в $cfgPath"
        $connect = "ssh $Name"
    } else {
        $connect = "ssh -p $FinalPort -i `"$KeyPath`" $VpsTarget"
    }

    # ---------- Claude Code ----------
    if ($InstallClaude) {
        Write-VpsStep 'Устанавливаю Claude Code на сервер...'
        $c3 = Invoke-VpsLive $VpsSsh ((Get-VpsSshArgs -P $FinalPort) + @($VpsTarget, "curl -fsSL $RepoRaw/setup-claude.sh | bash"))
        if ($c3 -ne 0) { $hadWarnings = $true; Write-VpsWarn "Установка Claude Code завершилась с ошибкой (код $c3)" }
    }

    Write-Host ''
    Write-Host '=================== ГОТОВО ===================' -ForegroundColor Green
    Write-Host "Подключение:  $connect"
    if ($cfgState) { Write-Host "VS Code:      F1 → Remote-SSH: Connect to Host → $Name" }
    Write-Host "Ключ:         $KeyPath"
    Write-Host '              Сохраните копию ключа: без него войти можно только через консоль в панели хостинга.'
    if ($InstallClaude) { Write-Host 'Claude Code:  после входа на сервер выполните  cc  (первый раз — вход в аккаунт Claude)' }
    if ($vpnLinks.Count -ge 2) {
        Write-Host ''
        Write-Host 'VPN — скопируйте ссылку и вставьте в приложение (Hiddify, v2rayN, v2rayNG, Streisand, V2Box, Happ):' -ForegroundColor Green
        Write-Host 'Профиль 1 — Reality (основной):'
        Write-Host $vpnLinks[0]
        Write-Host 'Профиль 2 — XHTTP (запасной, если первый не подключается):'
        Write-Host $vpnLinks[1]
        if ($incyLink) {
            Write-Host 'Маршрутизация для INCY — сайты РФ напрямую, остальное через VPN (открыть на устройстве с INCY или отсканировать QR выше):'
            Write-Host $incyLink
        }
        Write-Host "Ссылки сохранены: $vpnFile"
    }
    if ($hadWarnings) { Write-VpsWarn 'Были предупреждения — посмотрите вывод выше.' }
} catch {
    Write-Host ''
    Write-Host "[error] $($_.Exception.Message)" -ForegroundColor Red
    if ($PSCommandPath) { exit 1 }
} finally {
    if ($VpsTempDir) { Remove-Item -LiteralPath $VpsTempDir -Recurse -Force -ErrorAction SilentlyContinue }
    if ($VpsPrevEncoding) { try { [Console]::OutputEncoding = $VpsPrevEncoding } catch { } }
}
