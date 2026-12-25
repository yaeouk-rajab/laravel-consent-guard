#!/usr/bin/env bash
# Installs the package into a fresh Laravel application, the way a consumer
# would, and exercises both features over HTTP against real Postgres.
#
# Usage:
#   install-smoke-test.sh archive          # `git archive` of HEAD: what a release ships
#   install-smoke-test.sh packagist <ver>  # the published version from Packagist
#
# Needs a Postgres database owned by a superuser. Override with PGHOST, PGPORT,
# PGDATABASE, PGUSER, PGPASSWORD. The database's public schema is WIPED.
# LARAVEL (default ^13.0) picks the framework.
set -euo pipefail

mode="${1:?archive or packagist}"
export PGHOST="${PGHOST:-127.0.0.1}" PGPORT="${PGPORT:-5432}" PGDATABASE="${PGDATABASE:-consent_guard_smoke}"
export PGUSER="${PGUSER:-postgres}" PGPASSWORD="${PGPASSWORD:-postgres}"
app_password=consent_guard_app_password
repo="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
server=""
trap '[ -z "${server}" ] || kill "${server}" 2>/dev/null || true; rm -rf "${work}"' EXIT

psql -v ON_ERROR_STOP=1 -q <<SQL
DO \$do\$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'consent_guard_app') THEN
    CREATE ROLE consent_guard_app LOGIN PASSWORD '${app_password}';
  END IF;
END \$do\$;
DROP SCHEMA public CASCADE;
CREATE SCHEMA public;
GRANT USAGE ON SCHEMA public TO consent_guard_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO consent_guard_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO consent_guard_app;
SQL

echo "==> Creating a fresh Laravel application"
composer create-project --quiet --no-interaction --prefer-dist laravel/laravel "${work}/app" "${LARAVEL:-^13.0}"
cd "${work}/app"

case "${mode}" in
  archive)
    mkdir "${work}/package"
    git -C "${repo}" archive HEAD | tar -x -C "${work}/package"
    [ ! -e "${work}/package/tests" ] || { echo "tests/ leaked into the archive" >&2; exit 1; }
    composer config repositories.local \
      "{\"type\":\"path\",\"url\":\"${work}/package\",\"options\":{\"symlink\":false,\"versions\":{\"arb-rajab/laravel-consent-guard\":\"99.0.0\"}}}"
    constraint="99.0.0"
    ;;
  packagist) constraint="${2:?version required}" ;;
  *) echo "unknown mode: ${mode}" >&2; exit 1 ;;
esac

echo "==> composer require arb-rajab/laravel-consent-guard:${constraint}"
composer require --quiet --no-interaction --prefer-dist "arb-rajab/laravel-consent-guard:${constraint}"

# The app runs as the restricted role; migrations run as the owner.
cat >> .env <<ENV

DB_CONNECTION=pgsql
DB_HOST=${PGHOST}
DB_PORT=${PGPORT}
DB_DATABASE=${PGDATABASE}
DB_USERNAME=consent_guard_app
DB_PASSWORD=${app_password}
CONSENT_GUARD_AUDIT_CONNECTION=pgsql
SESSION_DRIVER=array
CACHE_STORE=array
ENV
sed -i '/^DB_CONNECTION=sqlite/d' .env
# An "owner" connection for the migration and the privilege step.
cat > app/Providers/AppServiceProvider.php <<'PHP'
<?php

namespace App\Providers;

use Illuminate\Support\ServiceProvider;

class AppServiceProvider extends ServiceProvider
{
    public function register(): void
    {
        config(['database.connections.owner' => array_merge(config('database.connections.pgsql'), [
            'username' => getenv('PGUSER'),
            'password' => getenv('PGPASSWORD'),
        ])]);
    }
}
PHP

cat > app/Models/User.php <<'PHP'
<?php

namespace App\Models;

use ArbRajab\ConsentGuard\Consent\Concerns\HasConsent;
use ArbRajab\ConsentGuard\Consent\Contracts\ConsentSubject;
use Illuminate\Foundation\Auth\User as Authenticatable;

class User extends Authenticatable implements ConsentSubject
{
    use HasConsent;

    protected $guarded = [];
}
PHP

cat > routes/web.php <<'PHP'
<?php

use App\Models\User;
use ArbRajab\ConsentGuard\AuditLog\AuditLogger;
use Illuminate\Support\Facades\Auth;
use Illuminate\Support\Facades\Route;

// Throwaway routes for the smoke test; the user is fixed instead of logged in.
$user = function () {
    $user = User::firstOrCreate(['email' => 'smoke@example.test'], ['name' => 'Smoke', 'password' => 'x']);
    Auth::setUser($user);

    return $user;
};

Route::get('/grant', fn () => [$user()->grantConsent('newsletter'), 'ok'][1]);
Route::get('/withdraw', fn () => [$user()->withdrawConsent('newsletter'), 'ok'][1]);
Route::get('/newsletter', fn () => 'subscribed')->middleware([\App\Http\Middleware\AsUser::class, 'consent-guard:newsletter']);
Route::get('/audit', function (AuditLogger $log) {
    $log->record(actorType: 'system', actorId: null, action: 'smoke', subjectType: 'run', subjectId: '1');

    return $log->verifyChain();
});
PHP
mkdir -p app/Http/Middleware
cat > app/Http/Middleware/AsUser.php <<'PHP'
<?php

namespace App\Http\Middleware;

use App\Models\User;
use Closure;
use Illuminate\Support\Facades\Auth;

class AsUser
{
    public function handle($request, Closure $next)
    {
        Auth::setUser(User::firstOrCreate(['email' => 'smoke@example.test'], ['name' => 'Smoke', 'password' => 'x']));

        return $next($request);
    }
}
PHP

echo "==> Publishing, migrating and securing the audit log"
php artisan vendor:publish --quiet --tag=consent-guard-config
php artisan vendor:publish --quiet --tag=consent-guard-migrations
php artisan migrate --quiet --force --database=owner
php artisan consent-guard:secure-audit-log --owner-connection=owner

port="${PORT:-8765}"
php artisan serve --port="${port}" >"${work}/serve.log" 2>&1 &
server=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${port}/up" && break; sleep 0.2; done

expect() { # <path> <status> [body substring]
  local status
  status="$(curl -s -o "${work}/body" -w '%{http_code}' "http://127.0.0.1:${port}$1")"
  if [ "${status}" != "$2" ] || { [ -n "${3:-}" ] && ! grep -qF "$3" "${work}/body"; }; then
    echo "FAIL: GET $1 gave ${status}: $(head -c 400 "${work}/body")" >&2
    tail -20 storage/logs/laravel.log >&2 || true
    exit 1
  fi
  echo "ok: GET $1 -> ${status}"
}

echo "==> Consent guard over HTTP"
expect /newsletter 403
expect /grant 200
expect /newsletter 200 subscribed
expect /withdraw 200
expect /newsletter 403

echo "==> Audit log"
expect /audit 200 '"valid":true'
if PGUSER=consent_guard_app PGPASSWORD="${app_password}" psql -v ON_ERROR_STOP=1 -qc "UPDATE audit_log_entries SET action = 'tampered'" 2>"${work}/psql"; then
  echo "FAIL: the application role could update the audit log" >&2
  exit 1
fi
grep -q 'permission denied' "${work}/psql"
echo "ok: the application role cannot update the audit log"
psql -v ON_ERROR_STOP=1 -qc "UPDATE audit_log_entries SET action = 'tampered'"
expect /audit 200 '"valid":false'
echo "==> PASS"
