#!/usr/bin/env bash

set -euo pipefail

nginx_config="${1:-/www/server/nginx/conf/nginx.conf}"
health_path="${2:-/docs/ai-agent/agent-request-lifecycle-runtime}"
detail_path="${3:-/docs/seo/search-growth-model}"
backup_file="${nginx_config}.jiang-blog-last-known-good"
candidate_file="$(mktemp)"
health_page="$(mktemp)"

old_rule='try_files $uri $uri/ =404;'
new_rule='try_files $uri $uri.html $uri/ =404;'
# 仅规范化非目录的文档路径，保留真实目录和查询参数。
slash_rule='if (!-d $request_filename) { rewrite ^(/docs/.+)/$ $1 permanent; }'
algorithm_redirect_rule='rewrite ^/docs/frontend/algorithms/([^/.]+)(?:\.html)?/?$ /docs/algorithms/$1 permanent;'

cleanup() {
  rm -f "$candidate_file" "$health_page"
}
trap cleanup EXIT

count_rule() {
  local rule="$1"

  # 通过环境变量原样传递规则，避免 awk 把正则中的反斜杠吃掉。
  EXPECTED_RULE="$rule" awk '
    BEGIN { expected = ENVIRON["EXPECTED_RULE"] }
    {
      line = $0
      sub(/^[[:space:]]*/, "", line)
      sub(/[[:space:]]*#.*/, "", line)
      sub(/[[:space:]]*$/, "", line)
      if (line == expected) count++
    }
    END { print count + 0 }
  ' "$nginx_config"
}

request_status() {
  local request_path="$1"
  local follow_redirects="${2:-false}"
  # 旧版 Bash 在严格模式下不能展开空数组，改用函数内的位置参数。
  set --

  # 只有检查跳转终点时才跟随重定向，其余检查保留首跳状态。
  if [[ "$follow_redirects" == "true" ]]; then
    set -- --location --max-redirs 4
  fi

  curl --silent --show-error --max-time 10 \
    "$@" \
    --output /dev/null \
    --write-out '%{http_code}' \
    --noproxy '*' \
    --resolve 'junfeng530.xyz:443:127.0.0.1' \
    "https://junfeng530.xyz${request_path}"
}

check_status() {
  local request_path="$1"
  local expected="$2"
  local follow_redirects="${3:-false}"
  local actual

  actual="$(request_status "$request_path" "$follow_redirects")"
  if [[ "$actual" != "$expected" ]]; then
    echo "Unexpected status for $request_path: expected=$expected actual=$actual" >&2
    return 1
  fi
}

check_clean_urls() {
  local attempt asset_path

  for attempt in 1 2 3 4 5; do
    # 栏目带参数直访必须直接成功，避免目录补斜杠与文章去斜杠形成循环。
    if check_status '/' '200' \
      && check_status "$health_path" '200' \
      && check_status '/docs/seo/?track=search-system' '200' \
      && check_status "$detail_path" '200' \
      && check_status "${detail_path}?track=search-system" '200' \
      && check_status "${health_path}/" '200' 'true' \
      && check_status "${health_path}.html" '200' \
      && check_status '/docs/frontend/algorithms/array' '301' \
      && check_status '/docs/frontend/algorithms/array/' '301' \
      && check_status '/docs/frontend/algorithms/array.html' '301' \
      && check_status '/docs/frontend/algorithms/array?source=legacy' '301' \
      && check_status '/docs/algorithms/array' '200' \
      && check_status '/__jiang_blog_missing_route__' '404'; then
      curl --fail --silent --show-error --max-time 10 \
        --noproxy '*' \
        --resolve 'junfeng530.xyz:443:127.0.0.1' \
        "https://junfeng530.xyz${health_path}" > "$health_page"
      asset_path="$(grep -oE '/assets/[^"[:space:]]+' "$health_page" | sed -n '1p' || true)"
      if [[ -z "$asset_path" ]] || ! check_status "$asset_path" '200'; then
        sleep 1
        continue
      fi
      return 0
    fi
    sleep 1
  done

  return 1
}

restore_config() {
  cp -p "$backup_file" "$nginx_config"
  nginx -t
  nginx -s reload
}

test -f "$nginx_config"

old_count="$(count_rule "$old_rule")"
new_count="$(count_rule "$new_rule")"
slash_count="$(count_rule "$slash_rule")"
algorithm_redirect_count="$(count_rule "$algorithm_redirect_rule")"

if [[ "$old_count" == "0" && "$new_count" == "1" && "$slash_count" == "1" && "$algorithm_redirect_count" == "1" ]]; then
  nginx -t
  check_clean_urls
  exit 0
fi

if [[ "$slash_count" != "0" ]] || [[ "$algorithm_redirect_count" != "0" ]] || ! { [[ "$old_count" == "1" && "$new_count" == "0" ]] || [[ "$old_count" == "0" && "$new_count" == "1" ]]; }; then
  echo "Refusing to edit $nginx_config: found old=$old_count new=$new_count slash=$slash_count algorithm_redirect=$algorithm_redirect_count." >&2
  exit 1
fi

cp -p "$nginx_config" "$backup_file"

# 直接复用检测规则，确保重复部署识别同一条重定向。
SLASH_RULE="$slash_rule" awk '
  {
    line = $0
    code = $0
    sub(/^[[:space:]]*/, "", code)
    sub(/[[:space:]]*#.*/, "", code)
    sub(/[[:space:]]*$/, "", code)
    if (code == "try_files $uri $uri/ =404;" || code == "try_files $uri $uri.html $uri/ =404;") {
      match(line, /^[[:space:]]*/)
      indent = substr(line, RSTART, RLENGTH)
      print indent "rewrite ^/docs/frontend/algorithms/([^/.]+)(?:\\.html)?/?$ /docs/algorithms/$1 permanent;"
      print indent ENVIRON["SLASH_RULE"]
    }
    if (code == "try_files $uri $uri/ =404;") {
      sub(/try_files \$uri \$uri\/ =404;/, "try_files $uri $uri.html $uri/ =404;", line)
    }
    print line
  }
' "$nginx_config" > "$candidate_file"

cp "$candidate_file" "$nginx_config"

if ! nginx -t; then
  restore_config
  exit 1
fi

if ! nginx -s reload; then
  restore_config
  exit 1
fi

if ! check_clean_urls; then
  restore_config
  echo "Clean URL health check failed; restored $backup_file." >&2
  exit 1
fi
