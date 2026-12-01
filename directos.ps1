# Avisa en Discord cuando un streamer de Twitch o Kick empieza directo.
# Se ejecuta cada pocos minutos (GitHub Actions lanzado por cron-job.org).
# Variables de entorno (secrets de GitHub):
#   TWITCH_CLIENT_ID, TWITCH_CLIENT_SECRET, KICK_CLIENT_ID, KICK_CLIENT_SECRET, DISCORD_WEBHOOK_DIRECTOS
# Prueba sin internet:  pwsh ./directos.ps1 -Prueba
param([switch]$Prueba)

$ErrorActionPreference = 'Stop'
$here       = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfg        = Get-Content (Join-Path $here 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$estadoPath = Join-Path $here 'estado.json'
$ahora      = [DateTime]::UtcNow
$gracia     = 20
if ($cfg.PSObject.Properties['minutosGracia']) { $gracia = [int]$cfg.minutosGracia }

function Write-Log([string]$m) { Write-Output ("[{0:yyyy-MM-dd HH:mm:ss}Z] {1}" -f [DateTime]::UtcNow, $m) }
function Get-Lista($v) { @(@($v) | Where-Object { $_ -and "$_".Trim() } | ForEach-Object { "$_".Trim().ToLowerInvariant() } | Select-Object -Unique) }
# Convierte la hora de inicio que dan Twitch/Kick (texto o DateTime) a UTC; si no hay, usa la hora actual
function ConvertTo-Utc($v) {
    if ($v -is [DateTime]) {
        if ($v.Kind -eq [DateTimeKind]::Local) { return $v.ToUniversalTime() }
        return [DateTime]::SpecifyKind($v, [DateTimeKind]::Utc)
    }
    $d = [DateTime]::MinValue
    $estilo = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if ($v -and [DateTime]::TryParse("$v", [Globalization.CultureInfo]::InvariantCulture, $estilo, [ref]$d)) { return $d }
    return [DateTime]::UtcNow
}
# Hora de Argentina (UTC-3, sin horario de verano)
function Get-HoraArgentina($v) { (ConvertTo-Utc $v).AddHours(-3).ToString('HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
function Split-Lotes($items, [int]$n) { for ($i = 0; $i -lt $items.Count; $i += $n) { ,@($items[$i..([Math]::Min($i + $n, $items.Count) - 1)]) } }

$twitchUsers = Get-Lista $cfg.twitch
$kickUsers   = Get-Lista $cfg.kick

# --- Estado anterior: quien estaba en directo y cuando se desconecto ---
$primeraVez = -not (Test-Path $estadoPath)
$estado = @{}
if (-not $primeraVez) {
    $prev = Get-Content $estadoPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($p in $prev.PSObject.Properties) { $estado[$p.Name] = @{ live = [bool]$p.Value.live; offlineAt = $p.Value.offlineAt } }
}

# --- Consultar directos ---
$enVivo = @()          # objetos: key, plataforma, login, nombre, titulo, juego, url
$okPlataforma = @{ twitch = $false; kick = $false }

if ($Prueba) {
    Write-Log 'MODO PRUEBA: datos de ejemplo, no se llama a Twitch, Kick ni Discord.'
    $enVivo += [pscustomobject]@{ key = 'twitch:rubius'; plataforma = 'Twitch'; login = 'rubius'; nombre = 'Rubius'; titulo = 'GTA VI con amigos'; juego = 'Grand Theft Auto VI'; inicio = '2026-12-01T21:30:05Z'; url = 'https://www.twitch.tv/rubius' }
    $enVivo += [pscustomobject]@{ key = 'kick:davooxeneize'; plataforma = 'Kick'; login = 'davooxeneize'; nombre = 'davooxeneize'; titulo = 'BUEN LUNES'; juego = 'Just Chatting'; inicio = '2026-12-01 02:15:00'; url = 'https://kick.com/davooxeneize' }
    $okPlataforma.twitch = $true; $okPlataforma.kick = $true
} else {
    # Twitch (API oficial Helix)
    if ($twitchUsers.Count -gt 0) {
        try {
            $tok = Invoke-RestMethod -Method Post -Uri 'https://id.twitch.tv/oauth2/token' -ContentType 'application/x-www-form-urlencoded' `
                   -Body @{ client_id = $env:TWITCH_CLIENT_ID; client_secret = $env:TWITCH_CLIENT_SECRET; grant_type = 'client_credentials' }
            $h = @{ 'Client-Id' = $env:TWITCH_CLIENT_ID; Authorization = "Bearer $($tok.access_token)" }
            $existen = @{}
            foreach ($lote in (Split-Lotes $twitchUsers 100)) {
                $q = ($lote | ForEach-Object { 'login=' + [uri]::EscapeDataString($_) }) -join '&'
                foreach ($u in (Invoke-RestMethod -Uri "https://api.twitch.tv/helix/users?$q" -Headers $h).data) { $existen[$u.login.ToLowerInvariant()] = $true }
                $q = ($lote | ForEach-Object { 'user_login=' + [uri]::EscapeDataString($_) }) -join '&'
                foreach ($s in (Invoke-RestMethod -Uri "https://api.twitch.tv/helix/streams?first=100&$q" -Headers $h).data) {
                    $login = $s.user_login.ToLowerInvariant()
                    $enVivo += [pscustomobject]@{ key = "twitch:$login"; plataforma = 'Twitch'; login = $login; nombre = $s.user_name
                                                  titulo = $s.title; juego = $s.game_name; inicio = $s.started_at; url = "https://www.twitch.tv/$login" }
                }
            }
            $faltan = @($twitchUsers | Where-Object { -not $existen.ContainsKey($_) })
            if ($faltan.Count) { Write-Log ("AVISO: estos usuarios de Twitch no existen (revisa el nombre): " + ($faltan -join ', ')) }
            $okPlataforma.twitch = $true
        } catch { Write-Log "ERROR consultando Twitch: $($_.Exception.Message)" }
    }

    # Kick (API publica oficial)
    if ($kickUsers.Count -gt 0) {
        try {
            $tok = Invoke-RestMethod -Method Post -Uri 'https://id.kick.com/oauth/token' -ContentType 'application/x-www-form-urlencoded' `
                   -Body @{ client_id = $env:KICK_CLIENT_ID; client_secret = $env:KICK_CLIENT_SECRET; grant_type = 'client_credentials' }
            $h = @{ Authorization = "Bearer $($tok.access_token)" }
            $existen = @{}
            foreach ($lote in (Split-Lotes $kickUsers 50)) {
                $q = ($lote | ForEach-Object { 'slug=' + [uri]::EscapeDataString($_) }) -join '&'
                foreach ($c in (Invoke-RestMethod -Uri "https://api.kick.com/public/v1/channels?$q" -Headers $h).data) {
                    $slug = "$($c.slug)".ToLowerInvariant()
                    $existen[$slug] = $true
                    if ($c.stream -and $c.stream.is_live) {
                        $juego = ''; if ($c.category) { $juego = $c.category.name }
                        $enVivo += [pscustomobject]@{ key = "kick:$slug"; plataforma = 'Kick'; login = $slug; nombre = $c.slug
                                                      titulo = $c.stream_title; juego = $juego; inicio = $c.stream.start_time; url = "https://kick.com/$slug" }
                    }
                }
            }
            $faltan = @($kickUsers | Where-Object { -not $existen.ContainsKey($_) })
            if ($faltan.Count) { Write-Log ("AVISO: estos canales de Kick no existen (revisa el nombre): " + ($faltan -join ', ')) }
            $okPlataforma.kick = $true
        } catch { Write-Log "ERROR consultando Kick: $($_.Exception.Message)" }
    }
}

# --- Comparar con el estado anterior y avisar ---
$circulo = [char]::ConvertFromUtf32(0x1F534)   # circulo rojo
$a       = [char]0x00E1                         # a con tilde
$o       = [char]0x00F3                         # o con tilde
$reloj   = [char]::ConvertFromUtf32(0x1F552)   # emoji de reloj
$cambios = $false
$vivosAhora = @{}
foreach ($v in $enVivo) {
    $vivosAhora[$v.key] = $true
    $prev = $estado[$v.key]
    if ($prev -and $prev.live) { continue }   # ya estaba en directo: no repetir

    # Si se corto hace poco (reconexion), no volver a avisar
    $reconexion = $false
    if ($prev -and $prev.offlineAt) {
        # (pwsh 7 ya convierte la fecha del JSON a DateTime; PowerShell 5 la deja como texto)
        if ($prev.offlineAt -is [DateTime]) { $off = $prev.offlineAt.ToUniversalTime() }
        else { $off = [DateTime]::Parse("$($prev.offlineAt)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) }
        if (($ahora - $off).TotalMinutes -lt $gracia) { $reconexion = $true }
    }

    $estado[$v.key] = @{ live = $true; offlineAt = $null }
    $cambios = $true

    if ($primeraVez) { Write-Log "Primera ejecucion: $($v.key) ya estaba en directo (no se avisa)."; continue }
    if ($reconexion) { Write-Log "$($v.key) se reconecto (no se avisa de nuevo)."; continue }

    $msg = "$circulo **$($v.nombre)** est$a en directo en $($v.plataforma)"
    if ($v.titulo) { $msg += ": *$($v.titulo.Trim())*" }
    if ($v.juego)  { $msg += " ($($v.juego))" }
    $msg += "`n$reloj Prendi$o a las **$(Get-HoraArgentina $v.inicio) hs** (hora Argentina)"
    $msg += "`n$($v.url)"
    if ($cfg.mencion) { $msg = "$($cfg.mencion) $msg" }

    if ($Prueba) { Write-Log "[PRUEBA] Se enviaria: $msg"; continue }
    if (-not $env:DISCORD_WEBHOOK_DIRECTOS) { Write-Log 'ERROR: falta el secret DISCORD_WEBHOOK_DIRECTOS.'; continue }
    try {
        $body = @{ content = $msg; allowed_mentions = @{ parse = @('everyone', 'roles', 'users') } } | ConvertTo-Json -Depth 5
        Invoke-RestMethod -Method Post -Uri $env:DISCORD_WEBHOOK_DIRECTOS -Body ([Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json; charset=utf-8' | Out-Null
        Write-Log "Aviso enviado: $($v.key)"
        Start-Sleep -Milliseconds 1200   # no saturar a Discord
    } catch { Write-Log "ERROR enviando a Discord ($($v.key)): $($_.Exception.Message)" }
}

# Quien estaba en directo y ya no: marcar como desconectado
# (solo si esa plataforma respondio bien, para no confundir un error con un fin de directo)
foreach ($k in @($estado.Keys)) {
    $plat = $k.Split(':')[0]
    if ($estado[$k].live -and -not $vivosAhora.ContainsKey($k) -and $okPlataforma[$plat]) {
        $estado[$k] = @{ live = $false; offlineAt = $ahora.ToString('o') }
        $cambios = $true
        Write-Log "$k termino el directo."
    }
}

$lista = (@($enVivo | ForEach-Object { $_.key }) -join ', ')
if (-not $lista) { $lista = 'nadie' }
Write-Log "En directo ahora: $lista"
if ($cambios -or $primeraVez) {
    $out = [ordered]@{}
    foreach ($k in ($estado.Keys | Sort-Object)) { $out[$k] = $estado[$k] }
    ($out | ConvertTo-Json -Depth 5) | Set-Content -Path $estadoPath -Encoding UTF8
    Write-Log 'estado.json actualizado.'
}
