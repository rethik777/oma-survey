<#
.SYNOPSIS
  Build the OMA frontend and deploy it to S3 behind CloudFront.

.DESCRIPTION
  Uploads dist/ in two passes so caching is correct:
    - Hashed build output (js/, css/, images/) gets a 1-year immutable cache.
    - index.html and the unhashed files copied from public/ get no-cache,
      so a new release is picked up immediately.
  Then invalidates the CloudFront paths that are not content-hashed.

.EXAMPLE
  .\deploy-s3.ps1 -Bucket oma-survey-frontend -DistributionId E1ABCDEF234567

.EXAMPLE
  .\deploy-s3.ps1 -Bucket oma-survey-frontend -DistributionId E1ABCDEF234567 -SkipBuild
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$Bucket,

  [Parameter(Mandatory = $true)]
  [string]$DistributionId,

  # Deploy the existing dist/ instead of rebuilding.
  [switch]$SkipBuild,

  # Also remove hashed assets in the bucket that are no longer in dist/.
  # Off by default: keeping them lets sessions that already loaded an old
  # index.html continue to fetch their chunks.
  [switch]$PruneOldAssets
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
  throw "AWS CLI not found on PATH. Install it: https://aws.amazon.com/cli/"
}

if (-not $SkipBuild) {
  Write-Host "==> Building production bundle" -ForegroundColor Cyan
  npm run build
  if ($LASTEXITCODE -ne 0) { throw "Build failed." }
}

if (-not (Test-Path 'dist/index.html')) {
  throw "dist/index.html not found. Run without -SkipBuild."
}

# VITE_API_BASE_URL is inlined into the bundle at build time, so a placeholder
# value cannot be fixed after the fact - it has to be caught before upload.
Write-Host "==> Checking baked-in API base URL" -ForegroundColor Cyan
$placeholder = Select-String -Path 'dist/js/*.js' -Pattern 'YOUR_EC2_PUBLIC_IP' -SimpleMatch -List -ErrorAction SilentlyContinue
if ($placeholder) {
  throw "dist/ still contains the placeholder API URL 'YOUR_EC2_PUBLIC_IP'. Set VITE_API_BASE_URL in .env.production and rebuild."
}
$insecure = Select-String -Path 'dist/js/*.js' -Pattern 'http://[^"'']*/api' -List -ErrorAction SilentlyContinue
if ($insecure) {
  Write-Warning "The bundle calls an http:// API. A CloudFront (https) page will block those requests as mixed content."
}

Write-Host "==> Uploading hashed assets (immutable)" -ForegroundColor Cyan
$syncArgs = @(
  's3', 'sync', 'dist/', "s3://$Bucket/",
  '--exclude', '*',
  '--include', 'js/*', '--include', 'css/*', '--include', 'images/*', '--include', 'fonts/*', '--include', 'assets/*',
  '--cache-control', 'public,max-age=31536000,immutable'
)
if ($PruneOldAssets) { $syncArgs += '--delete' }
aws @syncArgs
if ($LASTEXITCODE -ne 0) { throw "Asset upload failed." }

Write-Host "==> Uploading index.html and public/ files (no-cache)" -ForegroundColor Cyan
aws s3 sync dist/ "s3://$Bucket/" `
  --exclude 'js/*' --exclude 'css/*' --exclude 'images/*' --exclude 'fonts/*' --exclude 'assets/*' `
  --cache-control 'no-cache,must-revalidate' `
  --delete
if ($LASTEXITCODE -ne 0) { throw "index.html upload failed." }

Write-Host "==> Invalidating CloudFront" -ForegroundColor Cyan
# Only the non-hashed paths need invalidating; hashed filenames change per build.
$invalidation = aws cloudfront create-invalidation `
  --distribution-id $DistributionId `
  --paths '/' '/index.html' '/*.png' `
  --query 'Invalidation.Id' --output text
if ($LASTEXITCODE -ne 0) { throw "Invalidation failed." }

Write-Host ""
Write-Host "Deployed. Invalidation $invalidation is in progress." -ForegroundColor Green
Write-Host "Check status: aws cloudfront get-invalidation --distribution-id $DistributionId --id $invalidation"
