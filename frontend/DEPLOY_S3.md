# OMA Frontend — S3 + CloudFront + Custom Domain

Complete deployment runbook. The frontend is a static Vite/React SPA: `npm run build`
produces `dist/`, and that folder is the entire deployable artifact. No Node runtime
runs in AWS.

- [0. Where to start](#0-where-to-start)
- [1. Pick your architecture (do this first)](#1-pick-your-architecture-do-this-first)
- [2. Tooling — Windows / macOS / Linux](#2-tooling--windows--macos--linux)
- [3. AWS credentials](#3-aws-credentials)
- [4. TLS certificate in ACM (must be us-east-1)](#4-tls-certificate-in-acm-must-be-us-east-1)
- [5. S3 bucket](#5-s3-bucket)
- [6. CloudFront distribution](#6-cloudfront-distribution)
- [7. Bucket policy for OAC](#7-bucket-policy-for-oac)
- [8. DNS — by registrar](#8-dns--by-registrar)
- [9. Configure and build the frontend](#9-configure-and-build-the-frontend)
- [10. Deploy](#10-deploy)
- [11. Automate with GitHub Actions](#11-automate-with-github-actions)
- [12. Verification checklist](#12-verification-checklist)
- [13. Troubleshooting](#13-troubleshooting)
- [14. Cost](#14-cost)

Throughout, substitute your own values for:

| Placeholder | Example | Notes |
|---|---|---|
| `BUCKET` | `oma-survey-frontend` | Globally unique across all of AWS |
| `REGION` | `ap-south-1` | Bucket region. CloudFront is global |
| `DOMAIN` | `survey.example.com` | The domain users will visit |
| `ACCOUNT_ID` | `123456789012` | `aws sts get-caller-identity` |
| `DIST_ID` | `E1ABCDEF234567` | CloudFront distribution ID |
| `CERT_ARN` | `arn:aws:acm:us-east-1:…` | Must be us-east-1 |

---

## 0. Where to start

Order matters — several steps consume the output of an earlier one, and one of them
(DNS propagation) has a waiting period you want to start early.

```
 1. Decide architecture              ── Section 1   (5 min, but changes everything below)
 2. Install AWS CLI + configure      ── Sections 2–3
 3. Request ACM cert in us-east-1    ── Section 4   ← START THIS EARLY, needs DNS validation
 4. Create S3 bucket                 ── Section 5   (can run while cert validates)
 5. Create OAC (+ SPA function,      ── Section 6   (Option A only for the function)
    if using Option A)
 6. Create CloudFront distribution   ── Section 6   (needs cert + bucket + OAC [+ function])
 7. Apply bucket policy for OAC      ── Section 7   (needs the distribution ID)
 8. Point DNS at CloudFront          ── Section 8   (needs the distribution domain name)
 9. Set VITE_API_BASE_URL, build     ── Section 9
10. Upload + invalidate              ── Section 10
11. Verify                           ── Section 12
```

Steps 3 and 4 are independent — kick off the certificate request first, then create the
bucket while you wait for validation. The certificate is the usual bottleneck: DNS
validation typically completes in 5–30 minutes, but it cannot start until you add the
CNAME record, and CloudFront will not accept the certificate until its status is
`ISSUED`.

Total wall-clock for a first-time setup: roughly 45–90 minutes, most of it waiting on
certificate validation and the CloudFront distribution deploying (~5–15 min).

---

## 1. Pick your architecture (do this first)

The app authenticates with an httpOnly JWT cookie and sends `credentials: 'include'` on
every request (`src/config/api.ts:82`). How you expose the backend determines whether
that works at all.

### Option A — one distribution, `/api/*` routed to the backend (recommended)

CloudFront serves the static site from S3 at `/`, and forwards `/api/*` to your Spring
Boot backend as a second origin. The browser sees a single origin.

```
                      ┌─────────────────────────────┐
  user ──https──────► │  CloudFront  DOMAIN         │
                      │                             │
                      │  /*      ──► S3 (private)   │
                      │  /api/*  ──► EC2/ALB :8080  │
                      └─────────────────────────────┘
```

Why this is the better default here:

- **No mixed content.** CloudFront talks HTTPS to the browser and may talk plain HTTP to
  your EC2 origin. Your backend does *not* need its own TLS certificate.
- **No CORS.** Same origin, so `ALLOWED_ORIGINS` and preflight stop mattering.
- **Cookies stay first-party.** No `SameSite=None; Secure` needed — the JWT cookie just
  works, and it survives browsers that block third-party cookies.

Set `VITE_API_BASE_URL=/api` in `.env.production`.

### Option B — separate API domain

Static site on `DOMAIN`, backend on `api.example.com` with its own certificate.

Set `VITE_API_BASE_URL=https://api.example.com/api`. You must then also:

- Serve the backend over **HTTPS** (ACM cert on an ALB, or a reverse proxy). An HTTPS
  page cannot call `http://` — the browser blocks it as mixed content, and no frontend
  change can work around it.
- Add `https://DOMAIN` to `ALLOWED_ORIGINS` in `backend.env`.
- Set the JWT cookie with `SameSite=None; Secure`, since the request is now cross-site.
  Note that Safari's ITP and some privacy modes will still drop it.

| | Option A | Option B |
|---|---|---|
| Backend needs TLS cert | No | Yes |
| CORS config | Not needed | Required |
| Cookie attributes | Default (`Lax`) | `SameSite=None; Secure` |
| Blocked by 3rd-party-cookie policies | No | Sometimes |
| Extra CloudFront behavior | Yes | No |
| Backend can be swapped independently | Harder | Easier |

The rest of this document assumes **Option A** and calls out the Option B differences
where they occur.

---

## 2. Tooling — Windows / macOS / Linux

You need the AWS CLI v2, Node 20+, and git. Verify with `aws --version`, `node -v`.

### Windows

```powershell
winget install --id Amazon.AWSCLI --exact
winget install --id OpenJS.NodeJS.LTS --exact
```

Open a **new** terminal afterwards so `PATH` refreshes. (This is already installed on
your machine — AWS CLI 2.36.17, Node 24.15.)

### macOS

```bash
brew install awscli node
# or the official installer:
curl "https://awscli.amazonaws.com/AWSCLIV2.pkg" -o AWSCLIV2.pkg && sudo installer -pkg AWSCLIV2.pkg -target /
```

### Linux (x86_64)

```bash
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip
unzip awscliv2.zip && sudo ./aws/install
# Node via nodesource or nvm
curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash - && sudo apt install -y nodejs
```

> Do not use `apt install awscli` — distro packages are usually AWS CLI v1, which lacks
> several commands used below.

### Cross-platform note on the deploy script

`deploy-s3.ps1` is PowerShell. PowerShell 7 runs on macOS and Linux
(`brew install powershell` / `snap install powershell --classic`), so the same script
works everywhere. If you would rather not install it, the equivalent bash is in
[Section 10](#10-deploy).

---

## 3. AWS credentials

Run this yourself — it prompts for secrets:

```bash
aws configure
```

You need an IAM user or role with, at minimum:

- `s3:ListBucket`, `s3:PutObject`, `s3:DeleteObject` on the bucket
- `s3:CreateBucket`, `s3:PutBucketPolicy`, `s3:PutPublicAccessBlock` for initial setup
- `cloudfront:CreateDistribution`, `cloudfront:CreateInvalidation`,
  `cloudfront:GetDistribution`, `cloudfront:UpdateDistribution`,
  `cloudfront:CreateOriginAccessControl`
- `acm:RequestCertificate`, `acm:DescribeCertificate`
- `route53:ChangeResourceRecordSets`, `route53:ListHostedZones` (if using Route 53)

Confirm it works:

```bash
aws sts get-caller-identity
```

For CI, do **not** create long-lived access keys — use GitHub OIDC
([Section 11](#11-automate-with-github-actions)).

---

## 4. TLS certificate in ACM (must be us-east-1)

> **The single most common failure in this whole process.** CloudFront only reads
> certificates from **us-east-1 (N. Virginia)**, regardless of where your bucket or
> backend live. A certificate in any other region will simply not appear in the
> CloudFront dropdown, with no explanation.

Request a cert covering both the apex and `www`, so you can redirect one to the other
later without re-issuing:

### CLI

```bash
aws acm request-certificate \
  --region us-east-1 \
  --domain-name example.com \
  --subject-alternative-names www.example.com \
  --validation-method DNS \
  --query CertificateArn --output text
```

If you are deploying to a subdomain only, use `--domain-name survey.example.com` and
drop the SAN.

Fetch the DNS records you must create to prove ownership:

```bash
aws acm describe-certificate --region us-east-1 --certificate-arn CERT_ARN \
  --query 'Certificate.DomainValidationOptions[].ResourceRecord' --output table
```

That returns a `CNAME` name/value pair per domain. Add them at your DNS provider
([Section 8](#8-dns--by-registrar)). If your zone is in Route 53, ACM can write them for
you from the console with one click ("Create records in Route 53").

Poll until issued:

```bash
aws acm wait certificate-validated --region us-east-1 --certificate-arn CERT_ARN
```

### Console

ACM → **switch region to N. Virginia** → Request certificate → Public → enter domains →
DNS validation → Request → open the cert → Create records in Route 53 (or copy the CNAMEs).

Leave the validation CNAME records in place permanently — ACM uses them to auto-renew.

---

## 5. S3 bucket

Keep the bucket **private**. CloudFront reaches it through Origin Access Control (OAC);
nothing is ever served from S3 directly.

```bash
# us-east-1 is a special case: omit --create-bucket-configuration entirely
aws s3api create-bucket --bucket BUCKET --region REGION \
  --create-bucket-configuration LocationConstraint=REGION

aws s3api put-public-access-block --bucket BUCKET \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
```

Optional but recommended — keep prior releases for rollback:

```bash
aws s3api put-bucket-versioning --bucket BUCKET \
  --versioning-configuration Status=Enabled
```

> **Do not enable S3 static website hosting.** That endpoint is HTTP-only and does not
> support OAC or SigV4. You want the REST endpoint
> (`BUCKET.s3.REGION.amazonaws.com`), which is what the config below uses.
>
> The consequence: a request for a missing key returns **403**, not 404, because the
> CloudFront principal is not granted `s3:ListBucket`. That is why the error-response
> mapping in the next section covers 403 as well as 404.

---

## 6. CloudFront distribution

### 6a. Create the Origin Access Control

```bash
aws cloudfront create-origin-access-control --origin-access-control-config \
  'Name=oma-survey-oac,SigningProtocol=sigv4,SigningBehavior=always,OriginAccessControlOriginType=s3' \
  --query 'OriginAccessControl.Id' --output text
```

### 6b. Create the distribution

Templates are in `frontend/aws/`. Pick the one matching your architecture:

| Architecture | Template | Placeholders to fill |
|---|---|---|
| Option A (`/api/*` on the same distribution) | `cloudfront-distribution.with-api.template.json` | `CALLER_REFERENCE`, `DOMAIN`, `BUCKET`, `REGION`, `OAC_ID`, `CERT_ARN`, `BACKEND_HOST`, `SPA_FUNCTION_ARN` |
| Option B (separate API domain) | `cloudfront-distribution.template.json` | `CALLER_REFERENCE`, `DOMAIN`, `BUCKET`, `REGION`, `OAC_ID`, `CERT_ARN` |

For Option A, create and publish the SPA function first (see below) so you have
`SPA_FUNCTION_ARN`.

```bash
cd frontend/aws
cp cloudfront-distribution.template.json dist-config.json
# edit dist-config.json — CallerReference must be unique per create call
aws cloudfront create-distribution --distribution-config file://dist-config.json \
  --query 'Distribution.{Id:Id,Domain:DomainName}' --output table
```

The templates are plain JSON with no comment keys, because the AWS CLI rejects unknown
parameters — do not add any.

Note the returned **Id** (`DIST_ID`) and **DomainName**
(`dxxxxxxxxxxxxx.cloudfront.net`) — you need both for the next two sections.

Wait for it to finish rolling out:

```bash
aws cloudfront wait distribution-deployed --id DIST_ID
```

### The settings that actually matter

| Setting | Value | Why |
|---|---|---|
| Origin domain | `BUCKET.s3.REGION.amazonaws.com` | REST endpoint, **not** the `.s3-website-` one |
| Origin access | Origin access control, signing `always` | Keeps the bucket private |
| Viewer protocol policy | `redirect-to-https` | |
| Default root object | `index.html` | Otherwise `/` returns 403 |
| Compress objects | `true` | 505 kB `vendors` chunk → ~162 kB on the wire |
| Cache policy | `CachingOptimized` (`658327ea-…`) | Respects the `Cache-Control` headers the deploy script sets |
| Alternate domain names | `example.com`, `www.example.com` | Must be covered by the cert |
| Custom SSL certificate | your `CERT_ARN` | us-east-1 only |
| Security policy | `TLSv1.2_2021` | |

### SPA deep links (required — not optional)

`src/routes.ts` uses `createBrowserRouter` with real paths: `/`, `/login`,
`/instructions`, `/survey`, `/dashboard`. Only `/` exists as an S3 key. A user who
refreshes on `/survey`, or opens a bookmark, hits S3 for a key that is not there and
gets a 403.

There are two ways to fix it, and **which one you use depends on the architecture you
picked in Section 1.**

#### Option B (separate API domain) → custom error responses

Two entries, already in `cloudfront-distribution.template.json`:

| HTTP error code | Response page path | HTTP response code | Error caching min TTL |
|---|---|---|---|
| 403 | `/index.html` | 200 | 0 |
| 404 | `/index.html` | 200 | 0 |

Without these, only the landing page works and every refresh breaks.

Trade-off: this maps *genuinely* missing files to a 200 HTML page too, so a typo'd asset
URL returns HTML instead of a 404. That is the normal SPA compromise.

#### Option A (`/api/*` on the same distribution) → CloudFront Function

> **Do not use custom error responses in this setup.** `CustomErrorResponses` is a
> **distribution-wide** setting — it applies to every behavior, including `/api/*`. Your
> backend's real `401`, `403`, and `404` responses would be rewritten into `index.html`
> with a **200** status. `Login.tsx:53` checks `/credential/check`, `Dashboard.tsx:52`
> gates on the same call, and `apiClient.parseError` reads the status code — all of them
> would see "success" plus a blob of HTML. Sessions would appear valid when they are not.

Use `frontend/aws/spa-router.js` instead. It rewrites extension-less paths to
`/index.html` at viewer-request time and leaves `/api/*` untouched, so status codes from
the backend pass through intact.

```bash
cd frontend/aws
ETAG=$(aws cloudfront create-function \
  --name oma-spa-router \
  --function-config Comment="SPA routing",Runtime=cloudfront-js-2.0 \
  --function-code fileb://spa-router.js \
  --query 'ETag' --output text)

aws cloudfront publish-function --name oma-spa-router --if-match "$ETAG" \
  --query 'FunctionSummary.FunctionMetadata.FunctionARN' --output text
```

Put the returned ARN in `SPA_FUNCTION_ARN` in
`cloudfront-distribution.with-api.template.json`. That template already has
`CustomErrorResponses` set to `Quantity: 0` and the function wired to the default
behavior only.

Console: CloudFront → Functions → Create function → paste `spa-router.js` → Publish →
Distribution → Behaviors → Default (`*`) → Edit → Function associations →
Viewer request → CloudFront Functions → select it.

### The `/api/*` behavior (Option A only)

Add a second origin pointing at your backend and a cache behavior for `/api/*`.
`cloudfront-distribution.with-api.template.json` has this pre-wired. The critical
settings:

| Setting | Value | Why |
|---|---|---|
| Path pattern | `/api/*` | Must be listed **before** the default behavior |
| Origin protocol policy | `http-only`, port 8080 | Lets CloudFront reach plain-HTTP EC2 |
| Allowed methods | `GET,HEAD,OPTIONS,PUT,POST,PATCH,DELETE` | The survey submits data |
| Cache policy | `CachingDisabled` (`4135ea2d-…`) | Never cache authenticated API responses |
| Origin request policy | `AllViewerExceptHostHeader` (`b689b0a8-…`) | Forwards cookies, auth headers, query strings |

`AllViewerExceptHostHeader` matters: it forwards everything the viewer sent *except*
`Host`, so your Spring Boot app receives the EC2 hostname it expects rather than the
CloudFront domain.

Lock your EC2 security group so port 8080 only accepts traffic from CloudFront — use the
managed prefix list `com.amazonaws.global.cloudfront.origin-facing` as the source, rather
than `0.0.0.0/0`. Otherwise people can bypass CloudFront by hitting the IP directly.

### Console equivalent

CloudFront → Create distribution → Origin domain: pick the bucket from the dropdown →
Origin access: *Origin access control settings* → Create new OAC → Viewer protocol
policy: *Redirect HTTP to HTTPS* → Cache policy: *CachingOptimized* → Alternate domain
names: add yours → Custom SSL certificate: pick the ACM cert → Default root object:
`index.html` → Create. Then open the distribution → **Error pages** tab → add the two
entries from the table above → **Behaviors** tab → add `/api/*` if using Option A.

---

## 7. Bucket policy for OAC

The distribution must exist first — the policy references its ARN.

```bash
cd frontend/aws
sed -e "s/BUCKET/your-bucket/g" -e "s/ACCOUNT_ID/123456789012/g" -e "s/DIST_ID/E1ABCDEF234567/g" \
  bucket-policy.template.json > bucket-policy.json
aws s3api put-bucket-policy --bucket BUCKET --policy file://bucket-policy.json
```

On Windows PowerShell:

```powershell
cd frontend\aws
(Get-Content bucket-policy.template.json) `
  -replace 'BUCKET','your-bucket' -replace 'ACCOUNT_ID','123456789012' -replace 'DIST_ID','E1ABCDEF234567' |
  Set-Content bucket-policy.json -Encoding utf8
aws s3api put-bucket-policy --bucket BUCKET --policy file://bucket-policy.json
```

If you created the OAC in the console, AWS shows a "Copy policy" button and this is done
for you.

---

## 8. DNS — by registrar

You need up to two kinds of record:

1. **ACM validation CNAMEs** from [Section 4](#4-tls-certificate-in-acm-must-be-us-east-1) — add these first, keep them forever.
2. **The site record** pointing your domain at `dxxxxxxxxxxxxx.cloudfront.net`.

The catch for the site record: **a bare apex domain (`example.com`) cannot be a CNAME.**
That is a DNS protocol restriction, not an AWS one. Providers work around it with
proprietary alias records, and not all of them have one.

### Route 53 (easiest)

Apex and subdomains both use an **A record with Alias**, which is free and resolves
directly to the distribution.

```bash
HOSTED_ZONE_ID=$(aws route53 list-hosted-zones-by-name \
  --dns-name example.com --query 'HostedZones[0].Id' --output text | cut -d/ -f3)

cat > change.json <<'JSON'
{
  "Changes": [{
    "Action": "UPSERT",
    "ResourceRecordSet": {
      "Name": "example.com",
      "Type": "A",
      "AliasTarget": {
        "HostedZoneId": "Z2FDTNDATAQYW2",
        "DNSName": "dxxxxxxxxxxxxx.cloudfront.net",
        "EvaluateTargetHealth": false
      }
    }
  }]
}
JSON

aws route53 change-resource-record-sets --hosted-zone-id "$HOSTED_ZONE_ID" \
  --change-batch file://change.json
```

`Z2FDTNDATAQYW2` is a constant — it is the hosted zone ID of CloudFront itself, the same
for every distribution in every account. Add an identical record with
`"Type": "AAAA"` for IPv6, and repeat both for `www.example.com`.

Console: Route 53 → Hosted zones → your zone → Create record → toggle **Alias** on →
Route traffic to *Alias to CloudFront distribution* → pick it.

### GoDaddy

No apex alias support. Options:

- **Subdomain only** (`survey.example.com`): DNS Management → Add → Type `CNAME`,
  Name `survey`, Value `dxxxxxxxxxxxxx.cloudfront.net`, TTL 1 hour. Works fine.
- **Apex**: change the nameservers to Route 53's and manage DNS in AWS. GoDaddy's
  "Forwarding" feature is an HTTP redirect, not DNS — it breaks TLS and is not a
  substitute.

ACM validation records: Type `CNAME`, and **strip the trailing `.example.com`** from the
name ACM gives you — GoDaddy appends the zone automatically. Pasting the full name
creates `_x.example.com.example.com`, which silently never validates.

### Namecheap

Advanced DNS → Add New Record.

- Apex: **ALIAS Record**, Host `@`, Value `dxxxxxxxxxxxxx.cloudfront.net`.
- `www`: **CNAME Record**, Host `www`, Value `dxxxxxxxxxxxxx.cloudfront.net`.
- ACM validation: **CNAME Record**, Host = the ACM name minus `.example.com`.

Namecheap's ALIAS only works when using their BasicDNS nameservers.

### Cloudflare

Cloudflare flattens CNAMEs at the apex, so both apex and `www` are plain CNAME records.

- Type `CNAME`, Name `@` (or `www`), Target `dxxxxxxxxxxxxx.cloudfront.net`.
- **Set the proxy status to "DNS only" (grey cloud), at least initially.** Orange-cloud
  proxying puts Cloudflare's CDN in front of CloudFront — two CDNs stacked. It can work,
  but you must set SSL/TLS mode to **Full (strict)** or you get a redirect loop, and
  debugging cache behaviour through two layers is miserable.
- ACM validation CNAMEs must also be grey-cloud, or ACM cannot read them.

### Squarespace Domains (formerly Google Domains)

DNS → Custom records. Supports apex forwarding but not a true alias — use a subdomain
with a `CNAME`, or move nameservers to Route 53.

### Verify DNS before moving on

```bash
dig +short survey.example.com          # macOS / Linux
nslookup survey.example.com            # Windows
```

You want it resolving to CloudFront IPs or the `.cloudfront.net` name. Propagation is
usually minutes, but respect the old record's TTL — if it was 24h, that is your worst
case.

---

## 9. Configure and build the frontend

`VITE_API_BASE_URL` is **inlined into the JS bundle at build time**, not read at runtime.
Changing it later means a rebuild and re-upload — you cannot patch it in S3.

Edit `frontend/.env.production`:

```env
# Option A (recommended) — same-origin via the CloudFront /api/* behavior
VITE_API_BASE_URL=/api

# Option B — separate API domain (must be https)
# VITE_API_BASE_URL=https://api.example.com/api

VITE_RECAPTCHA_SITE_KEY=6LePxXAsAAAAAEvvSb8dciBIAoDbKvPIvYC6MCXW
VITE_APP_NAME=OMA Survey
VITE_APP_VERSION=1.0.0
VITE_ENVIRONMENT=production
```

The value shipped in the repo is the placeholder `http://YOUR_EC2_PUBLIC_IP:8080/api`.
`deploy-s3.ps1` refuses to upload a bundle that still contains it.

Then:

```bash
cd frontend
npm ci
npm run build
```

**Also update these, or production will fail in ways the build cannot catch:**

- **reCAPTCHA** — add your domain to the allowed domains for site key
  `VITE_RECAPTCHA_SITE_KEY` in the Google reCAPTCHA admin console. Keys are
  domain-locked; verification fails on any origin not listed.
- **CORS (Option B only)** — add `https://DOMAIN` to `ALLOWED_ORIGINS` in `backend.env`.

---

## 10. Deploy

```powershell
cd frontend
.\deploy-s3.ps1 -Bucket BUCKET -DistributionId DIST_ID
```

The script builds, refuses to ship a placeholder API URL, uploads with per-file cache
headers, and invalidates CloudFront. Flags: `-SkipBuild` to ship the current `dist/`,
`-PruneOldAssets` to delete superseded hashed files.

### Why two upload passes

| Path | `Cache-Control` | Reason |
|---|---|---|
| `js/`, `css/`, `images/`, `fonts/`, `assets/` | `public,max-age=31536000,immutable` | Filenames are content-hashed — a new build produces new names, so these can be cached forever |
| `index.html`, `*.png` from `public/` | `no-cache,must-revalidate` | Filenames are stable but contents change; caching these strands users on an old bundle |

Getting this backwards is the classic "I deployed but users see the old site" bug. Your
`public/` folder holds four unhashed PNGs (~1.9 MB), which is why the second pass exists.

### Bash equivalent

```bash
cd frontend
npm run build

grep -rq 'YOUR_EC2_PUBLIC_IP' dist/js/ && { echo "Placeholder API URL still in bundle"; exit 1; }

aws s3 sync dist/ "s3://$BUCKET/" \
  --exclude '*' --include 'js/*' --include 'css/*' --include 'images/*' \
  --include 'fonts/*' --include 'assets/*' \
  --cache-control 'public,max-age=31536000,immutable'

aws s3 sync dist/ "s3://$BUCKET/" \
  --exclude 'js/*' --exclude 'css/*' --exclude 'images/*' \
  --exclude 'fonts/*' --exclude 'assets/*' \
  --cache-control 'no-cache,must-revalidate' --delete

aws cloudfront create-invalidation --distribution-id "$DIST_ID" \
  --paths '/' '/index.html' '/*.png'
```

Invalidate only the non-hashed paths. Invalidating `/*` on every deploy works but burns
your 1,000 free paths per month quickly.

---

## 11. Automate with GitHub Actions

Use OIDC so no AWS keys are stored in GitHub.

### One-time IAM setup

Create an OIDC identity provider for `token.actions.githubusercontent.com`, then a role
whose trust policy restricts it to this repository:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "arn:aws:iam::ACCOUNT_ID:oidc-provider/token.actions.githubusercontent.com" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": { "token.actions.githubusercontent.com:aud": "sts.amazonaws.com" },
      "StringLike": { "token.actions.githubusercontent.com:sub": "repo:YOUR_ORG/YOUR_REPO:ref:refs/heads/main" }
    }
  }]
}
```

Keep the `sub` condition narrow — a wildcard there lets any repo assume the role.

### Workflow

Save as `.github/workflows/deploy-frontend.yml`:

```yaml
name: Deploy frontend

on:
  push:
    branches: [main]
    paths: ['frontend/**', '.github/workflows/deploy-frontend.yml']
  workflow_dispatch:

permissions:
  id-token: write   # required for OIDC
  contents: read

concurrency:
  group: deploy-frontend
  cancel-in-progress: false

jobs:
  deploy:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: frontend
    steps:
      - uses: actions/checkout@v4

      - uses: actions/setup-node@v4
        with:
          node-version: '20'
          cache: npm
          cache-dependency-path: frontend/package-lock.json

      - run: npm ci

      - name: Build
        run: npm run build
        env:
          VITE_API_BASE_URL: ${{ vars.VITE_API_BASE_URL }}
          VITE_RECAPTCHA_SITE_KEY: ${{ vars.VITE_RECAPTCHA_SITE_KEY }}
          VITE_ENVIRONMENT: production

      - name: Fail if placeholder API URL survived
        run: |
          if grep -rq 'YOUR_EC2_PUBLIC_IP' dist/js/; then
            echo "::error::Placeholder API URL is baked into the bundle"; exit 1
          fi

      - uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: arn:aws:iam::ACCOUNT_ID:role/oma-frontend-deploy
          aws-region: REGION

      - name: Upload hashed assets
        run: |
          aws s3 sync dist/ s3://${{ vars.S3_BUCKET }}/ \
            --exclude '*' --include 'js/*' --include 'css/*' --include 'images/*' \
            --include 'fonts/*' --include 'assets/*' \
            --cache-control 'public,max-age=31536000,immutable'

      - name: Upload entry point
        run: |
          aws s3 sync dist/ s3://${{ vars.S3_BUCKET }}/ \
            --exclude 'js/*' --exclude 'css/*' --exclude 'images/*' \
            --exclude 'fonts/*' --exclude 'assets/*' \
            --cache-control 'no-cache,must-revalidate' --delete

      - name: Invalidate CloudFront
        run: |
          aws cloudfront create-invalidation \
            --distribution-id ${{ vars.CLOUDFRONT_DISTRIBUTION_ID }} \
            --paths '/' '/index.html' '/*.png'
```

Set `VITE_API_BASE_URL`, `VITE_RECAPTCHA_SITE_KEY`, `S3_BUCKET`, and
`CLOUDFRONT_DISTRIBUTION_ID` under Settings → Secrets and variables → Actions →
**Variables**. Note that Vite env vars are baked into public JS — they are not secrets,
so Variables is the correct place, not Secrets.

`vars.VITE_API_BASE_URL` overrides `.env.production` because Vite reads real environment
variables at build time with higher precedence than `.env` files.

---

## 12. Verification checklist

```bash
# 1. HTTPS works and HTTP redirects
curl -sI http://DOMAIN | head -1                 # expect 301
curl -sI https://DOMAIN | head -1                # expect 200

# 2. Deep link returns the app, not a 403
curl -sI https://DOMAIN/survey | head -1         # expect 200

# 3. index.html is not cached, assets are
curl -sI https://DOMAIN/ | grep -i cache-control            # no-cache
curl -sI https://DOMAIN/js/<hashed>.js | grep -i cache-control  # immutable

# 4. Compression is on
curl -sI -H 'Accept-Encoding: gzip,br' https://DOMAIN/js/<hashed>.js | grep -i content-encoding

# 5. Bucket is genuinely private
curl -sI https://BUCKET.s3.REGION.amazonaws.com/index.html | head -1   # expect 403

# 6. Option A only: backend error codes survive, NOT rewritten to 200/index.html
curl -sI https://DOMAIN/api/credential/check | head -1   # expect 401/403, never 200
curl -s  https://DOMAIN/api/credential/check | head -c 40 # expect JSON, never "<!DOCTYPE"
```

Check 6 is the one people skip. If it returns `200` and HTML, your auth is silently
broken — the frontend will treat every unauthenticated user as logged in.

Then in a browser, with DevTools open:

- [ ] Landing page renders, no console errors
- [ ] Refresh on `/survey` and `/dashboard` — the app loads, no 403
- [ ] Network tab: API calls go to the expected origin and return 2xx
- [ ] Login succeeds and the JWT cookie is set (Application → Cookies)
- [ ] Navigate away and back — session persists
- [ ] reCAPTCHA does not report a domain error
- [ ] Padlock is present; no mixed-content warnings

---

## 13. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Certificate missing from the CloudFront dropdown | Not in us-east-1 | Re-request in us-east-1 |
| Cert stuck at `PENDING_VALIDATION` | CNAME wrong — usually a doubled zone suffix | `dig +short _x.example.com CNAME`; strip the zone from the record name at GoDaddy/Namecheap |
| `403 AccessDenied` on every path | Bucket policy missing or `SourceArn` wrong | Re-apply [Section 7](#7-bucket-policy-for-oac) |
| `/` works, `/survey` 403s | SPA routing not configured | Option B: add the 403/404→`/index.html` error responses. Option A: attach `spa-router.js` as a viewer-request function |
| API 401/403 arrives as 200 with HTML body; user appears logged in when they are not | `CustomErrorResponses` set on a distribution that also serves `/api/*` — it is distribution-wide | Set `CustomErrorResponses` to `Quantity: 0` and use `spa-router.js` instead |
| `CNAMEAlreadyExists` on create | Another distribution claims that alias | Find it: `aws cloudfront list-distributions --query "DistributionList.Items[].{Id:Id,A:Aliases.Items}"` |
| Blank page, console: `Failed to load module` | Stale `index.html` referencing deleted chunks | Cache headers reversed; re-run the deploy, invalidate `/index.html` |
| Console: "Mixed Content: blocked" | HTTPS page calling `http://` API | Switch to Option A, or put TLS on the backend |
| API returns 200 in curl but browser shows CORS error | Option B without `ALLOWED_ORIGINS` | Add `https://DOMAIN` to `backend.env` |
| Login succeeds but next request is 401 | Cross-site cookie dropped | Option A, or set `SameSite=None; Secure` |
| `502` from `/api/*` | Security group blocks CloudFront, or wrong port | Allow the `com.amazonaws.global.cloudfront.origin-facing` prefix list on 8080 |
| `NoSuchBucket` from the CLI | Wrong region or wrong endpoint style | Origin must be `BUCKET.s3.REGION.amazonaws.com` |
| Old content after deploy | CloudFront still caching | `aws cloudfront create-invalidation --distribution-id DIST_ID --paths '/*'` once, then fix headers |

Useful:

```bash
aws cloudfront get-distribution --id DIST_ID --query 'Distribution.Status'
aws acm describe-certificate --region us-east-1 --certificate-arn CERT_ARN --query 'Certificate.Status'
```

---

## 14. Cost

For a survey app with modest traffic, this is close to free:

| Item | Cost |
|---|---|
| S3 storage (~5 MB) | negligible |
| CloudFront | 1 TB/month + 10M requests free (perpetual free tier) |
| ACM public certificate | free |
| Route 53 hosted zone | $0.50/month per zone |
| Route 53 alias queries to CloudFront | free |
| Invalidations | 1,000 paths/month free, then $0.005/path |

Realistically ~$0.50/month plus whatever the backend costs.

---

## Notes

- `dist/` is gitignored — build in CI or locally, never commit it.
- `public/what is oma.png` has spaces in the filename. S3 stores it fine and the CLI
  encodes the key, but avoid adding more.
- The build warns that `vendors` exceeds 500 kB (~162 kB gzipped). Cosmetic — CloudFront
  compression is what reaches the user.
- To roll back, re-run the deploy from the previous commit. Keeping `-PruneOldAssets`
  off means old hashed chunks stay in the bucket, so in-flight sessions do not break
  mid-deploy.
