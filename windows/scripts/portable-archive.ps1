function Write-PortableArchive {
  param(
    [Parameter(Mandatory)] [string] $ContentDirectory,
    [Parameter(Mandatory)] [string] $ArchivePath
  )

  # Compress beside the final archive so a failed write leaves the previous ZIP intact.
  $archiveName = [IO.Path]::GetFileName($ArchivePath)
  $temporaryZip = Join-Path (Split-Path -Parent $ArchivePath) ".$archiveName.$([guid]::NewGuid()).zip"
  try {
    $entries = (Get-ChildItem -LiteralPath $ContentDirectory).FullName
    Compress-Archive -LiteralPath $entries -DestinationPath $temporaryZip
    if ([IO.File]::Exists($ArchivePath)) {
      [IO.File]::Replace($temporaryZip, $ArchivePath, [NullString]::Value)
    } else {
      [IO.File]::Move($temporaryZip, $ArchivePath)
    }
  } finally {
    if (Test-Path -LiteralPath $temporaryZip) {
      Remove-Item -LiteralPath $temporaryZip -Force -ErrorAction Continue
    }
  }
}
