// Seeds the Pokémon in /pokemon through the running API (login, upload to S3, create).
// Usage, after setup_connection.sh:  npm run seed:pokemon -w backend
// Optional: API_URL (default http://localhost:5000), ADMIN_EMAIL / ADMIN_PASSWORD (default admin / admin).
import { readdir, readFile } from 'node:fs/promises';
import { basename, extname } from 'node:path';

const api = process.env.API_URL ?? 'http://localhost:5000';
const dir = new URL('../../pokemon/', import.meta.url);
const contentTypes: Record<string, string> = { '.png': 'image/png', '.jpg': 'image/jpeg', '.webp': 'image/webp' };

// file name (without extension) -> Pokémon
const roster: Record<string, { name: string; types: string[]; description: string }> = {
  charizard: { name: 'Charizard', types: ['fire', 'flying'], description: 'Flame Pokémon. Its fire gets hotter after hard battles.' },
  eevie: { name: 'Eevee', types: ['normal'], description: 'Evolution Pokémon. It can evolve into many forms.' },
  moltres: { name: 'Moltres', types: ['fire', 'flying'], description: 'Flame Pokémon. A legendary bird of fire.' },
  zapdos: { name: 'Zapdos', types: ['electric', 'flying'], description: 'Electric Pokémon. A legendary bird of lightning.' },
};

let token = '';

async function call<T>(path: string, body?: unknown, method = body ? 'POST' : 'GET'): Promise<T> {
  const response = await fetch(`${api}${path}`, {
    method,
    headers: { 'content-type': 'application/json', ...(token && { authorization: `Bearer ${token}` }) },
    body: body ? JSON.stringify(body) : undefined,
  });
  if (!response.ok) throw new Error(`${method} ${path} -> ${response.status} ${await response.text()}`);
  return response.json() as Promise<T>;
}

async function uploadImage(file: URL): Promise<string> {
  const contentType = contentTypes[extname(file.pathname)];
  const { url, fields, key } = await call<{ url: string; fields: Record<string, string>; key: string }>(
    '/uploads/presign', { contentType });
  const form = new FormData();
  for (const [name, value] of Object.entries(fields)) form.append(name, value);
  form.append('file', new Blob([await readFile(file)], { type: contentType })); // file must come last
  const upload = await fetch(url, { method: 'POST', body: form });
  if (!upload.ok) throw new Error(`S3 upload -> ${upload.status} ${await upload.text()}`);
  return (await call<{ key: string }>('/uploads/confirm', { key })).key;
}

const login = await call<{ token: string }>('/auth/login', {
  email: process.env.ADMIN_EMAIL ?? 'admin',
  password: process.env.ADMIN_PASSWORD ?? 'admin',
});
token = login.token;

for (const name of (await readdir(dir)).sort()) {
  const pokemon = roster[basename(name, extname(name))];
  if (!pokemon || !contentTypes[extname(name)]) continue; // skips the Zone.Identifier files too
  const existing = await call<{ items: { name: string }[] }>(`/pokemon?q=${encodeURIComponent(pokemon.name)}`);
  if (existing.items.some((item) => item.name.toLowerCase() === pokemon.name.toLowerCase())) {
    console.log(`skip ${pokemon.name} (already exists)`);
    continue;
  }
  const imageKey = await uploadImage(new URL(name, dir));
  await call('/pokemon', { ...pokemon, imageKey });
  console.log(`added ${pokemon.name} (${name})`);
}
