param(
    [ValidateRange(2,30)][int]$Seconds = 10,
    [string]$Title,
    [string]$Artist,
    [string]$SongUrl,
    [string]$ReportPath
)

$ErrorActionPreference = 'Stop'
$sessionDir = Join-Path ([IO.Path]::GetTempPath()) ("listen-together-" + [guid]::NewGuid().ToString()); $audioPath = Join-Path $sessionDir "playback.wav"
New-Item -ItemType Directory -Path $sessionDir | Out-Null
try {
    $references = foreach ($package in 'NAudio.Core', 'NAudio.Wasapi') {
        $id = $package.ToLowerInvariant()
        $version = '2.2.1'
        $archive = Join-Path $sessionDir "$id.zip"
        $expanded = Join-Path $sessionDir $id
        $uri = "https://api.nuget.org/v3-flatcontainer/$id/$version/$id.$version.nupkg"
        Invoke-WebRequest -Uri $uri -OutFile $archive -TimeoutSec 20
        Expand-Archive -LiteralPath $archive -DestinationPath $expanded
        $dll = Join-Path $expanded "lib/netstandard2.0/$package.dll"
        # Load in memory so Windows can delete the temporary package after analysis.
        $stream = [IO.File]::OpenRead($dll)
        try { [Runtime.Loader.AssemblyLoadContext]::Default.LoadFromStream($stream) | Out-Null }
        finally { $stream.Dispose() }
        $dll
    }
    $source = @'
using System;
using System.Threading;
using NAudio.Wave;

public static class PlaybackCapture {
    public static long Record(string path, int seconds) {
        using (var capture = new WasapiLoopbackCapture())
        using (var writer = new WaveFileWriter(path, capture.WaveFormat))
        using (var stopped = new ManualResetEventSlim()) {
            Exception failure = null;
            long bytes = 0;
            capture.DataAvailable += (sender, data) => {
                writer.Write(data.Buffer, 0, data.BytesRecorded);
                bytes += data.BytesRecorded;
            };
            capture.RecordingStopped += (sender, result) => {
                failure = result.Exception;
                stopped.Set();
            };
            capture.StartRecording();
            if (!stopped.Wait(seconds * 1000)) capture.StopRecording();
            if (!stopped.Wait(3000)) throw new TimeoutException("Playback capture did not stop");
            if (failure != null) throw failure;
            return bytes;
        }
    }
}
'@
    $references += (Get-ChildItem "$PSHOME/ref/*.dll").FullName
    Add-Type -TypeDefinition $source -ReferencedAssemblies $references
    $audioPath = Join-Path $sessionDir 'playback.wav'
    if ([PlaybackCapture]::Record($audioPath, $Seconds) -eq 0) {
        throw 'No audio was captured from the default Windows playback device.'
    }
    $json = & node (Join-Path $PSScriptRoot 'analyze.cjs') $audioPath
    if ($LASTEXITCODE -ne 0) { throw 'Playback analysis failed.' }
    $analysis = $json | ConvertFrom-Json
    $analysis | Add-Member -NotePropertyName time_reference -NotePropertyValue capture_start
    $track = [ordered]@{
        title = $Title
        artist = $Artist
        source = if ($Title -or $Artist) { 'user_provided' } else { 'unknown' }
        url = $null
        verified_from_audio = $false
    }
    if ($SongUrl) {
        $uri = [uri]$SongUrl
        if ($uri.Scheme -ne 'https' -or $uri.Host -ne 'music.163.com' -or
            $uri.PathAndQuery -notmatch '^/song\?id=([0-9]+)(?:&|$)') {
            throw 'Expected a NetEase song URL with a numeric id.'
        }
        $track.url = "https://music.163.com/song?id=$($Matches[1])"
        try {
            $page = Invoke-WebRequest -Uri $track.url -TimeoutSec 8
            if ($page.Content -match '<title>(.*?)</title>') {
                $label = [Net.WebUtility]::HtmlDecode($Matches[1])
                if ($label -match '^(.+?) - (.+?) - 单曲 - 网易云音乐$') {
                    if (!$Title) { $track.title = $Matches[1] }
                    if (!$Artist) { $track.artist = $Matches[2] }
                    $track.source = if ($Title -or $Artist) { 'provided_and_link' } else { 'netease_page' }
                }
            }
        } catch {
            Write-Warning 'Song lookup failed. The audio analysis is still available.'
        }
    }
    $analysis | Add-Member -NotePropertyName track -NotePropertyValue $track
    $analysis | Add-Member -NotePropertyName metric_notes -NotePropertyValue @{
        time = 'Seconds relative to the start of capture.'
        rms_dbfs = 'Average signal energy by window.'
        high_frequency_proxy = 'Relative brightness proxy within this recording.'
        quiet_ranges = 'Low-energy intervals, potentially containing audible sound.'
    }
    $report = $analysis | ConvertTo-Json -Depth 6
    if ($ReportPath) {
        New-Item -ItemType File -Path $ReportPath -ErrorAction Stop | Out-Null
        Set-Content -LiteralPath $ReportPath -Value $report -Encoding utf8
    }
    $report
} finally {
    if (Test-Path -LiteralPath $audioPath) { Remove-Item -LiteralPath $audioPath -Force }; try { [IO.Directory]::Delete($sessionDir, $true) } catch [IO.IOException] {} catch [UnauthorizedAccessException] {}
}
