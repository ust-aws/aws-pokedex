#!/usr/bin/env bash
set -euo pipefail
umask 077

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
repo_dir=$(pwd -P)
region=ap-southeast-1
rds_ca=/etc/pokedex/rds-ca.pem
site_dir=/var/www/pokedex
export PATH="/usr/bin:$PATH"

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

[[ $EUID -ne 0 ]] || fail 'Run this script as the EC2 login user.'
[[ -r $rds_ca && -d node_modules ]] || fail 'Run ./ec2_setup.sh first.'
[[ $(node --version) == v24.* ]] || fail 'Run ./ec2_setup.sh to install Node.js 24.'

if [[ -e backend/.env || -e frontend/.env ]]; then
  read -r -p 'Replace the existing .env files? [y/N] ' replace_env
  [[ ${replace_env,,} == y || ${replace_env,,} == yes ]] || exit 0
fi

read -r -p 'RDS endpoint hostname: ' db_host
read -r -p 'Database name [postgres]: ' db_name
read -r -p 'Database username [postgres]: ' db_user
IFS= read -rs -p 'Database password [postgres]: ' db_password
printf '\n'
read -r -p 'S3 images bucket name: ' bucket
read -r -p 'Public EC2 URL (http://your-public-dns): ' site_url

hostname_pattern='[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]'
[[ $db_host =~ ^${hostname_pattern}$ ]] || fail 'Enter the RDS hostname without a port or protocol.'
[[ $bucket =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] || fail 'Enter the workshop S3 bucket name.'
site_url=${site_url%/}
[[ $site_url =~ ^http://(${hostname_pattern})$ ]] || fail 'Enter the EC2 hostname or IP address with http://.'
site_host=${BASH_REMATCH[1]}

sudo -n true
db_user=$(node -p 'encodeURIComponent(process.argv[1])' -- "${db_user:-postgres}")
db_name=$(node -p 'encodeURIComponent(process.argv[1])' -- "${db_name:-postgres}")
db_password=$(printf '%s' "${db_password:-postgres}" | node -p 'encodeURIComponent(require("node:fs").readFileSync(0, "utf8"))')
jwt_secret=$(node -e 'const { existsSync, readFileSync } = require("node:fs"); const { parseEnv } = require("node:util"); const { randomBytes } = require("node:crypto"); const previous = existsSync("backend/.env") && parseEnv(readFileSync("backend/.env", "utf8")).JWT_SECRET; console.log(previous && /^[a-f0-9]{64}$/.test(previous) ? previous : randomBytes(32).toString("hex"));')

staging=$(mktemp -d "$repo_dir/.env.setup.XXXXXX")
trap 'rm -rf -- "$staging"' EXIT
cat > "$staging/backend.env" <<EOF
DATABASE_URL=postgresql://${db_user}:${db_password}@${db_host}:5432/${db_name}?sslmode=verify-full&sslrootcert=${rds_ca}
JWT_SECRET=${jwt_secret}
PORT=5000
CORS_ORIGIN=${site_url}
AWS_REGION=${region}
IMAGES_BUCKET=${bucket}
WORKSHOP_ADMIN_LOGIN=true
EOF
cat > "$staging/frontend.env" <<EOF
NEXT_PUBLIC_API_URL=/api
NEXT_PUBLIC_IMAGES_BASE_URL=https://${bucket}.s3.${region}.amazonaws.com
NEXT_PUBLIC_WORKSHOP_ADMIN_LOGIN=true
EOF
unset db_password jwt_secret
mv -fT -- "$staging/backend.env" backend/.env
mv -fT -- "$staging/frontend.env" frontend/.env

npm run db:migrate -w backend
node --env-file=backend/.env --input-type=module -e '
  import { sql } from "drizzle-orm";
  import { db, pool } from "./backend/src/db/index.ts";
  import { users } from "./backend/src/db/schema.ts";
  import { seedAdmin } from "./backend/scripts/seed-admin.ts";

  const email = "admin";
  try {
    const [existing] = await db.select({ role: users.role }).from(users)
      .where(sql`lower(${users.email}) = ${email} and ${users.deletedAt} is null`);
    if (existing?.role === "admin") {
      console.log(`Admin already exists: ${email}`);
    } else {
      await seedAdmin(email, "admin");
      console.log(`Admin created: ${email}`);
    }
  } catch {
    console.error("Cannot create the workshop admin. Check the database connection and existing accounts.");
    process.exitCode = 1;
  } finally {
    await pool.end();
  }
'

npm run build -w frontend
[[ -s frontend/out/index.html ]] || fail 'The frontend build did not produce index.html.'
sudo install -d -m 0755 "$site_dir"
sudo rsync -a --chmod=D755,F644 --delete frontend/out/ "$site_dir/"

cat > "$staging/aws-pokedex.service" <<EOF
[Unit]
Description=Pokédex API
Wants=network-online.target
After=network-online.target

[Service]
User=$(id -un)
WorkingDirectory=${repo_dir}/backend
ExecStart=/usr/bin/node --env-file=.env src/server.ts
Environment=NODE_ENV=production
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

cat > "$staging/pokedex.conf" <<EOF
server_names_hash_bucket_size 128;

server {
    listen 80;
    server_name ${site_host};
    root ${site_dir};
    index index.html;

    location /api/ {
        proxy_pass http://127.0.0.1:5000/;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF

sudo install -m 0644 "$staging/aws-pokedex.service" /etc/systemd/system/aws-pokedex.service
sudo install -m 0644 "$staging/pokedex.conf" /etc/nginx/conf.d/pokedex.conf
sudo nginx -t
sudo systemctl daemon-reload
sudo systemctl enable aws-pokedex nginx
sudo systemctl restart aws-pokedex nginx

if ! curl -fsS --retry 8 --retry-all-errors --retry-delay 2 --max-time 10 \
  -H "Host: $site_host" http://127.0.0.1/api/health; then
  fail 'The API health check failed. Run sudo journalctl -u aws-pokedex -n 50.'
fi
curl -fsS --max-time 10 -H "Host: $site_host" http://127.0.0.1/ -o /dev/null
printf '\nOpen %s\n' "$site_url"

cat <<MSG

Paste these into the S3 console for bucket ${bucket}.

Permissions > Cross-origin resource sharing (CORS) > Edit:
[{"AllowedOrigins":["${site_url}"],"AllowedMethods":["POST"],"AllowedHeaders":["*"],"MaxAgeSeconds":3000}]

Permissions > Bucket policy > Edit (turn off the public bucket policy blocks first):
{"Version":"2012-10-17","Statement":[{"Sid":"PublicReadImages","Effect":"Allow","Principal":"*","Action":"s3:GetObject","Resource":"arn:aws:s3:::${bucket}/images/*"}]}
MSG
