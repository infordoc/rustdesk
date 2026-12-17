<#
Gera o instalador da marca a partir do executavel do release do fork, com o pacote RDPKG injetado:
custom.txt assinado (servidor, opcoes e canal de atualizacao), executavel interno <Brand>.exe,
release.txt e printer_driver_adapter.dll vazio.

Saida em -OutputDir, no padrao de nomes do RustDesk:
    <marca>-<release>-x86_64.exe, .sha256, <marca>-update.json e .sig (metadata de atualizacao)

Uso:
    .\tools\New-BrandedInstaller.ps1                  # InforDesk, release padrao
    .\tools\New-BrandedInstaller.ps1 -Brand OutraMarca -ReleaseTag 1.5.6-1 -AssetName rustdesk-1.5.6-x86_64.exe
#>
[CmdletBinding()]
param(
    [string]$Brand = "InforDesk",
    # Mesmo formato do --config: base64 do JSON {host, relay, api, key}, invertido
    [string]$ConfigString = "==Qfi0DM3EFMF9WWDdWVDRkNzV0Upd1TVJlQpVXQ2VTYaBzTGBFMLh0dkFlM4BjdiojI5V2aiwiIiojIpBXYiwiIiojI5FGblJnIsISbvNmLj9GZy9mZulmLuBndiojI0N3boJye",
    [string]$SeedFile = "$env:USERPROFILE\.rustdesk-fork-keys\infordoc-signing-seed.b64",
    [string]$PythonExe = "python",
    [string]$RepoOwner = "infordoc",
    [string]$RepoName = "rustdesk",
    [string]$ReleaseTag = "1.5.5-2",
    [string]$AssetName = "rustdesk-1.5.5-x86_64.exe",
    # Executavel base ja baixado; quando informado, nao baixa do release
    [string]$BaseExePath = "",
    [string]$OutputDir = ""
)

$ErrorActionPreference = "Stop"

if ($Brand -notmatch '^[A-Za-z0-9_][A-Za-z0-9_-]*$' -or $Brand -ieq "RustDesk") { throw "Brand invalido: use letras, numeros, _ ou - (nao use RustDesk)." }
if ($ReleaseTag -notmatch '^\d+\.\d+\.\d+(-\d+)?$') { throw "ReleaseTag invalida: use X.Y.Z ou X.Y.Z-N (ex.: 1.5.5-1)." }
if (-not (Test-Path -LiteralPath $SeedFile)) { throw "Seed nao encontrada: $SeedFile" }
& $PythonExe -c "import brotli, nacl" 2>$null
if ($LASTEXITCODE -ne 0) { throw "Instale as dependencias: $PythonExe -m pip install brotli pynacl" }

$Chars = $ConfigString.ToCharArray()
[Array]::Reverse($Chars)
$Server = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(-join $Chars)) | ConvertFrom-Json
if (-not $Server.host -or -not $Server.key) { throw "ConfigString sem host ou key." }

$RepoRoot = Split-Path $PSScriptRoot -Parent
if (-not $OutputDir) { $OutputDir = Join-Path $RepoRoot "dist" }
$PackageId = $Brand.ToLowerInvariant()
$FileName = "$PackageId-$ReleaseTag-x86_64.exe"
$UpdateRepo = "$RepoOwner/$RepoName"
$UpdateKey = (& $PythonExe (Join-Path $PSScriptRoot "sign_update_metadata.py") --seed-file $SeedFile --print-public-key)
if ($LASTEXITCODE -ne 0 -or -not $UpdateKey) { throw "Falha ao obter a chave publica de atualizacao." }
$Work = Join-Path ([IO.Path]::GetTempPath()) ("branded-" + [Guid]::NewGuid().ToString("N"))
$PkgDir = Join-Path $Work "pkg"
New-Item -ItemType Directory -Path $PkgDir -Force | Out-Null

try {
    Write-Host "1. Assinando custom.txt de $Brand..." -ForegroundColor Cyan
    $Extra = [ordered]@{
        'default-settings'  = [ordered]@{
            'custom-rendezvous-server' = $Server.host
            'relay-server'             = $Server.relay
            'api-server'               = $Server.api
            'key'                      = $Server.key
            'hide-powered-by-me'       = 'Y'
            'hide-stop-service'        = 'Y'
            'allow-auto-update'        = 'Y'
        }
        # Sem servico a interface encerra; forca a criacao do servico mesmo se stop-service ficou salvo
        'override-settings' = [ordered]@{ 'stop-service' = '' }
        # Canal de atualizacao lido por src/updater/custom_channel.rs
        'update-repo'       = $UpdateRepo
        'update-key'        = $UpdateKey.Trim()
    }
    $ExtraFile = Join-Path $Work "extra.json"
    [IO.File]::WriteAllText($ExtraFile, ($Extra | ConvertTo-Json -Depth 3), (New-Object Text.UTF8Encoding $false))
    & $PythonExe (Join-Path $PSScriptRoot "sign_custom_client.py") --seed-file $SeedFile --app-name $Brand --extra-json $ExtraFile --out (Join-Path $PkgDir "custom.txt")
    if ($LASTEXITCODE -ne 0) { throw "Falha ao assinar o custom.txt." }

    # O adaptador de impressao encerra o processo com exit(3) quando a marca nao e RustDesk
    [IO.File]::WriteAllBytes((Join-Path $PkgDir "printer_driver_adapter.dll"), [byte[]]@())
    # Revisao instalada, comparada pelo canal de atualizacao com a do ultimo release
    [IO.File]::WriteAllText((Join-Path $PkgDir "release.txt"), $ReleaseTag, [Text.Encoding]::ASCII)

    Write-Host "2. Gerando pacote RDPKG..." -ForegroundColor Cyan
    $Blob = Join-Path $Work "package.bin"
    & $PythonExe (Join-Path $RepoRoot "libs\portable\generate.py") -f $PkgDir -e "$Brand.exe" --package $Blob | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Falha ao gerar o pacote." }

    $BaseExe = Join-Path $Work $AssetName
    if ($BaseExePath) {
        Write-Host "3. Usando executavel base $BaseExePath..." -ForegroundColor Cyan
        Copy-Item -LiteralPath $BaseExePath -Destination $BaseExe -Force
    }
    else {
        Write-Host "3. Baixando $AssetName ($ReleaseTag)..." -ForegroundColor Cyan
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $Url = "https://github.com/$RepoOwner/$RepoName/releases/download/$([Uri]::EscapeDataString($ReleaseTag))/$AssetName"
        Invoke-WebRequest -Uri $Url -OutFile $BaseExe -UseBasicParsing
    }

    Write-Host "4. Injetando o pacote no executavel..." -ForegroundColor Cyan
    if (-not ('BrandedResWriter' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
public static class BrandedResWriter {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr BeginUpdateResourceW(string file, bool deleteExisting);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool UpdateResourceW(IntPtr update, IntPtr type, string name, ushort lang, byte[] data, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool EndUpdateResourceW(IntPtr update, bool discard);
    public static void Write(string file, string name, byte[] data) {
        IntPtr h = BeginUpdateResourceW(file, false);
        if (h == IntPtr.Zero) throw new IOException("BeginUpdateResource falhou: " + Marshal.GetLastWin32Error());
        if (!UpdateResourceW(h, (IntPtr)10, name, 1033, data, (uint)data.Length)) { EndUpdateResourceW(h, true); throw new IOException("UpdateResource falhou: " + Marshal.GetLastWin32Error()); }
        if (!EndUpdateResourceW(h, false)) throw new IOException("EndUpdateResource falhou: " + Marshal.GetLastWin32Error());
    }
}
'@
    }
    [BrandedResWriter]::Write($BaseExe, 'RDPKG', [IO.File]::ReadAllBytes($Blob))

    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
    $Output = Join-Path $OutputDir $FileName
    Copy-Item -LiteralPath $BaseExe -Destination $Output -Force
    $Hash = (Get-FileHash -LiteralPath $Output -Algorithm SHA256).Hash
    Set-Content -LiteralPath "$Output.sha256" -Value "$Hash  $FileName" -Encoding ASCII

    Write-Host "5. Assinando metadata de atualizacao..." -ForegroundColor Cyan
    & $PythonExe (Join-Path $PSScriptRoot "sign_update_metadata.py") --seed-file $SeedFile --package-id $PackageId --release-id $ReleaseTag --repo $UpdateRepo --file $Output --out-dir $OutputDir
    if ($LASTEXITCODE -ne 0) { throw "Falha ao assinar o metadata de atualizacao." }

    Write-Host "Instalador gerado: $Output" -ForegroundColor Green
    Write-Host "SHA-256: $Hash"
}
finally {
    Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
}
