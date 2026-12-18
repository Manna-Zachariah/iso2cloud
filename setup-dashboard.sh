#!/usr/bin/env bash
# iso2cloud - Phase 2: dashboard setup on the Pextra VM
# Creates the public front page, the login-protected dashboard,
# the status file, the `st` update command, and the Nginx site.
# Safe to run more than once (it rewrites the files each time).
set -euo pipefail

WEB=/var/www/iso2cloud
ISO_DIR="$HOME/iso2cloud/iso"
ISO=ubuntu-24.04.5-live-server-amd64.iso
DASH_USER="${1:-professor}"   # dashboard login name: bash setup-dashboard.sh <username>

echo "==> Creating folders"
sudo mkdir -p "$WEB/dashboard"
sudo chown -R "$USER": "$WEB"
mkdir -p "$HOME/iso2cloud/bin"

echo "==> Writing style.css"
cat > "$WEB/style.css" << 'CSS_EOF'
:root{--bg:#f6f7f9;--card:#fff;--ink:#16202a;--muted:#5b6672;--line:#e3e7ec;--accent:#2563eb;--ok:#15803d;--run:#b45309;--bad:#b91c1c}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,Helvetica,Arial,sans-serif}
.wrap{max-width:980px;margin:0 auto;padding:40px 20px 60px}
h1{font-size:2.2rem;margin:.2em 0}
h2{font-size:1.15rem;margin:0 0 12px}
.eyebrow{text-transform:uppercase;letter-spacing:.08em;font-size:.78rem;color:var(--muted);margin:0}
.lead{font-size:1.15rem;color:var(--muted);max-width:720px}
.muted{color:var(--muted);font-size:.9rem}
.card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:20px;margin:18px 0}
.flow{display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin:24px 0;color:var(--muted)}
.flow span{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:6px 10px;color:var(--ink)}
.btn{display:inline-block;background:var(--accent);color:#fff;text-decoration:none;padding:10px 16px;border-radius:8px;font-weight:600}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:18px}
ol.stages{list-style:none;padding:0;margin:0}
.stage{display:flex;gap:14px;align-items:center;padding:12px 0;border-top:1px solid var(--line)}
.stage:first-child{border-top:0}
.num{width:28px;height:28px;border-radius:50%;display:grid;place-items:center;background:var(--bg);font-weight:600;flex:none}
.stage>div{flex:1}
.sname{font-weight:600}
.sdetail{color:var(--muted);font-size:.9rem;word-break:break-all}
.pill{font-size:.8rem;font-weight:600;padding:3px 10px;border-radius:999px;background:var(--bg);color:var(--muted)}
.done .pill,.done .num{background:#dcfce7;color:var(--ok)}
.running .pill{background:#fef3c7;color:var(--run)}
.failed .pill{background:#fee2e2;color:var(--bad)}
table{width:100%;border-collapse:collapse;font-size:.95rem}
th,td{text-align:left;padding:8px 10px;border-top:1px solid var(--line);vertical-align:top}
thead th{border-top:0;color:var(--muted);font-weight:600}
tbody th{font-weight:600;width:34%}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:.88rem;word-break:break-all}
.server a{font-family:ui-monospace,Menlo,monospace;color:var(--accent);word-break:break-all}
.server a.off{color:var(--muted);font-family:inherit}
footer{margin-top:30px;color:var(--muted);font-size:.85rem}
CSS_EOF

echo "==> Writing public front page"
cat > "$WEB/index.html" << 'HOME_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>iso2cloud · ISO to Multi-Cloud Image Pipeline</title>
<link rel="stylesheet" href="/style.css">
</head>
<body>
<main class="wrap">
<p class="eyebrow">Cloud Computing Final Project · Option 2 · Northeastern University</p>
<h1>iso2cloud</h1>
<p class="lead">A pipeline that turns a standard Ubuntu ISO into deployable cloud machine images, then proves them by launching real servers on AWS and Microsoft Azure.</p>
<div class="flow">
<span>Ubuntu 24.04 ISO</span>→<span>Pextra private cloud · QEMU/KVM</span>→<span>AWS AMI</span><span>Azure image</span>→<span>Live VMs on both clouds</span>
</div>
<a class="btn" href="/dashboard/">Open pipeline dashboard →</a>
<p class="muted">Login required.</p>
<footer>Built and hosted on the NEU Pextra private cloud.</footer>
</main>
</body>
</html>
HOME_EOF

echo "==> Writing dashboard page"
cat > "$WEB/dashboard/index.html" << 'DASH_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>iso2cloud · Pipeline Dashboard</title>
<link rel="stylesheet" href="/style.css">
</head>
<body>
<main class="wrap">
<p class="eyebrow">iso2cloud · Pipeline Dashboard</p>
<h1>ISO → AWS &amp; Azure</h1>
<p class="muted" id="updated"></p>

<section class="card"><h2>Pipeline stages</h2><ol class="stages" id="stages"></ol></section>

<div class="grid">
  <section class="card server"><h2>AWS · EC2 server</h2><p>Booted from the custom AMI:</p><a id="link-aws" class="off">Not deployed yet</a></section>
  <section class="card server"><h2>Azure · Virtual machine</h2><p>Booted from the custom image:</p><a id="link-azure" class="off">Not deployed yet</a></section>
</div>

<section class="card"><h2>Results</h2><table><tbody id="results"></tbody></table></section>

<section class="card"><h2>Same image, two clouds: what changes</h2>
<table>
<thead><tr><th></th><th>AWS</th><th>Azure</th></tr></thead>
<tbody>
<tr><th>Hypervisor</th><td>Nitro (KVM-based)</td><td>Hyper-V</td></tr>
<tr><th>Disk format</th><td>RAW</td><td>Fixed-size VHD, 1 MiB aligned</td></tr>
<tr><th>Upload path</th><td>EBS Direct API → EBS snapshot</td><td>AzCopy → managed disk</td></tr>
<tr><th>Image</th><td>AMI registered from snapshot</td><td>Managed image</td></tr>
<tr><th>Boot mode</th><td>UEFI</td><td>Generation 2 (UEFI)</td></tr>
<tr><th>First-boot setup</th><td>cloud-init (EC2 datasource)</td><td>cloud-init + Azure Linux Agent</td></tr>
<tr><th>Firewall</th><td>Security group (22, 80)</td><td>Network security group (22, 80)</td></tr>
</tbody>
</table>
</section>

<footer>Hosted on the NEU Pextra private cloud. <a id="link-github" hidden>Source on GitHub</a></footer>
</main>
<script>
const label = {done: 'Done', running: 'Running', pending: 'Pending', failed: 'Failed'};
async function load() {
  const s = await (await fetch('status.json?t=' + Date.now())).json();
  document.getElementById('updated').textContent =
    s.updated ? 'Last updated ' + new Date(s.updated).toLocaleString() : '';

  const ol = document.getElementById('stages');
  ol.replaceChildren();
  s.stages.forEach((st, i) => {
    const li = document.createElement('li');
    li.className = 'stage ' + st.status;
    li.innerHTML = '<span class="num"></span><div><div class="sname"></div><div class="sdetail"></div></div><span class="pill"></span>';
    li.querySelector('.num').textContent = i + 1;
    li.querySelector('.sname').textContent = st.name;
    li.querySelector('.sdetail').textContent = st.detail || '';
    li.querySelector('.pill').textContent = label[st.status] || st.status;
    ol.append(li);
  });

  const tb = document.getElementById('results');
  tb.replaceChildren();
  Object.entries(s.results).forEach(([k, v]) => {
    const tr = document.createElement('tr');
    const th = document.createElement('th');
    const td = document.createElement('td');
    th.textContent = k; td.textContent = v; td.className = 'mono';
    tr.append(th, td); tb.append(tr);
  });

  for (const c of ['aws', 'azure']) {
    const a = document.getElementById('link-' + c);
    const u = s.links[c];
    if (u) { a.href = u; a.textContent = u; a.classList.remove('off'); }
    else { a.removeAttribute('href'); a.textContent = 'Not deployed yet'; a.classList.add('off'); }
  }
  const g = document.getElementById('link-github');
  if (s.links.github) { g.href = s.links.github; g.hidden = false; }
}
load();
setInterval(load, 15000);
</script>
</body>
</html>
DASH_EOF

echo "==> Writing status.json (starting state)"
cat > "$WEB/dashboard/status.json" << 'JSON_EOF'
{
  "updated": "",
  "stages": [
    {"id": "iso",     "name": "Verify Ubuntu ISO (SHA-256)", "status": "pending", "detail": ""},
    {"id": "install", "name": "Unattended install into a virtual disk (QEMU/KVM + Autoinstall)", "status": "pending", "detail": ""},
    {"id": "prepare", "name": "Make cloud-ready (cloud-init, drivers, test page, generalize)", "status": "pending", "detail": ""},
    {"id": "convert", "name": "Convert disk formats (RAW for AWS, fixed VHD for Azure)", "status": "pending", "detail": ""},
    {"id": "aws",     "name": "AWS: EBS snapshot → AMI → launch EC2", "status": "pending", "detail": ""},
    {"id": "azure",   "name": "Azure: managed disk → image → launch VM", "status": "pending", "detail": ""}
  ],
  "results": {
    "Build host": "NEU Pextra VM · Debian 13 · QEMU 10.0 · nested KVM",
    "Source ISO": "pending",
    "ISO SHA-256": "pending",
    "AMI ID": "pending",
    "AWS region": "pending",
    "Azure image": "pending",
    "Azure region": "pending"
  },
  "links": {"aws": "", "azure": "", "github": ""}
}
JSON_EOF

echo "==> Installing the 'st' dashboard update command"
cat > "$HOME/iso2cloud/bin/st" << 'ST_EOF'
#!/usr/bin/env bash
# Update the dashboard:
#   st stage <id> <done|running|pending|failed> [detail]
#   st result "<name>" "<value>"
#   st link <aws|azure|github> <url>
set -euo pipefail
F=/var/www/iso2cloud/dashboard/status.json
tmp=$(mktemp)
case "${1:-}" in
  stage)  jq --arg id "$2" --arg s "$3" --arg d "${4:-}" '(.stages[] | select(.id == $id)) |= (.status = $s | .detail = $d)' "$F" > "$tmp" ;;
  result) jq --arg k "$2" --arg v "$3" '.results[$k] = $v' "$F" > "$tmp" ;;
  link)   jq --arg k "$2" --arg v "$3" '.links[$k] = $v' "$F" > "$tmp" ;;
  *) sed -n '3,5p' "$0"; rm -f "$tmp"; exit 1 ;;
esac
jq --arg t "$(date -u +%FT%TZ)" '.updated = $t' "$tmp" > "$F"
rm -f "$tmp"
ST_EOF
chmod +x "$HOME/iso2cloud/bin/st"
grep -q 'iso2cloud/bin' "$HOME/.bashrc" || echo 'export PATH="$HOME/iso2cloud/bin:$PATH"' >> "$HOME/.bashrc"
export PATH="$HOME/iso2cloud/bin:$PATH"

echo "==> Recording Phase 1 (verified ISO) on the dashboard"
if [ -f "$ISO_DIR/SHA256SUMS" ]; then
  SUM=$(grep "$ISO" "$ISO_DIR/SHA256SUMS" | cut -d' ' -f1)
  st result "Source ISO" "$ISO"
  st result "ISO SHA-256" "$SUM"
  st stage iso done "Matches Ubuntu's official SHA256SUMS"
else
  echo "   (SHA256SUMS not found in $ISO_DIR - skipping)"
fi

echo "==> Configuring Nginx"
sudo tee /etc/nginx/sites-available/iso2cloud > /dev/null << 'NGINX_EOF'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    root /var/www/iso2cloud;
    index index.html;

    location / {
        try_files $uri $uri/ =404;
    }

    location /dashboard/ {
        auth_basic "iso2cloud dashboard";
        auth_basic_user_file /etc/nginx/.htpasswd;
        add_header Cache-Control "no-store";
        try_files $uri $uri/ =404;
    }
}
NGINX_EOF
sudo rm -f /etc/nginx/sites-enabled/default
sudo ln -sf /etc/nginx/sites-available/iso2cloud /etc/nginx/sites-enabled/iso2cloud

echo
echo "==> Create the dashboard login for user '$DASH_USER'"
echo "    Type a password (twice). Nothing shows while you type. Write it down."
sudo htpasswd -c /etc/nginx/.htpasswd "$DASH_USER"
sudo chown root:www-data /etc/nginx/.htpasswd
sudo chmod 640 /etc/nginx/.htpasswd

echo "==> Starting Nginx"
sudo nginx -t
sudo systemctl enable --now nginx
sudo systemctl reload nginx

echo
echo "==> Tests"
curl -s -o /dev/null -w "front page: %{http_code}  (want 200)\n" http://localhost/
curl -s -o /dev/null -w "dashboard without login: %{http_code}  (want 401)\n" http://localhost/dashboard/
echo
echo "Done. Phase 2 complete."
