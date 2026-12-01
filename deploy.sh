#!/usr/bin/env bash
# nginx load balancer on Azure: 1 LB VM + 3 backend VMs.
#
# Usage (Azure Cloud Shell, Bash):
#   bash deploy.sh                   # deploy everything (default algorithm: weighted)
#   bash deploy.sh deploy ip_hash    # deploy with a given algorithm
#   bash deploy.sh switch least_conn # change the algorithm on the existing LB
#   bash deploy.sh test              # send 12 requests through the LB
#   bash deploy.sh cleanup           # delete everything (stops billing)
#
# Algorithms: rr | weighted | ip_hash | least_conn | backup
#
# Optional overrides: RG=my-rg LOC=westeurope SIZE=Standard_B2ats_v2 BACKENDS=2 bash deploy.sh
# BACKENDS defaults to 2 (quota-friendly). Use BACKENDS=3 if your regional quota allows 8+ vCPUs.

set -euo pipefail

RG=${RG:-lb-project}
LOC=${LOC:-francecentral}   # if blocked on your subscription: westeurope, uksouth, northeurope
SIZE=${SIZE:-Standard_B1s}  # if unavailable in the region: Standard_B2ats_v2 or Standard_B2s
IMAGE=Ubuntu2204
ADMIN=azureuser
BACKENDS=${BACKENDS:-2}     # 2 backends + 1 LB = 6 vCPUs with B2ats_v2 (fits a 6-core regional quota)

ACTION=${1:-deploy}
ALGO=${2:-weighted}

# ---------------------------------------------------------------- helpers

lb_ip() {
  az vm show -d -g "$RG" -n lb --query publicIps -o tsv
}

# Builds apply.sh, which writes /etc/nginx/conf.d/lb.conf on the LB VM
# for the chosen algorithm, then reloads nginx.
build_apply_script() {
  local algo=$1 directive="" servers="" extra="" i
  local weights=(3 2 1)
  case "$algo" in
    rr|weighted|backup) ;;                           # handled in the loop below
    ip_hash)    directive="    ip_hash;" ;;          # static, sticky by client IP
    least_conn) directive="    least_conn;" ;;       # dynamic, fewest active connections
    *) echo "Unknown algorithm: $algo (use rr|weighted|ip_hash|least_conn|backup)"; exit 1 ;;
  esac

  for i in $(seq 1 "$BACKENDS"); do
    extra=""
    # weighted: static weights 3, 2, 1 ...
    if [ "$algo" = "weighted" ]; then extra=" weight=${weights[$((i-1))]:-1}"; fi
    # backup: the last backend is only used if the others fail
    if [ "$algo" = "backup" ] && [ "$i" -eq "$BACKENDS" ]; then extra=" backup"; fi
    servers+="    server 10.0.1.1${i}${extra} max_fails=2 fail_timeout=10s;"$'\n'
  done

  cat > apply.sh <<EOF
set -e
cloud-init status --wait || true
cat > /etc/nginx/conf.d/lb.conf <<'CONF'
# algorithm: ${algo}
upstream backend {
${directive}
${servers}}

server {
    listen 80;
    location / {
        proxy_pass http://backend;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_next_upstream error timeout http_502 http_503;
    }
}
CONF
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl reload nginx
echo "nginx configured with algorithm: ${algo}"
EOF
}

apply_algo() {
  local algo=$1
  echo ">> Applying algorithm '$algo' on the load balancer..."
  build_apply_script "$algo"
  az vm run-command invoke -g "$RG" -n lb --command-id RunShellScript \
    --scripts @apply.sh --query 'value[0].message' -o tsv
}

wait_for_lb() {
  local ip=$1
  echo ">> Waiting for the LB and backends to answer (can take 1-3 min)..."
  for _ in $(seq 1 30); do
    if curl -sf --max-time 5 "http://$ip" >/dev/null; then return 0; fi
    sleep 10
  done
  echo "!! The LB did not answer in time. Check: az vm run-command invoke -g $RG -n lb --command-id RunShellScript --scripts 'systemctl status nginx; nginx -t'"
  return 1
}

run_test() {
  local ip
  ip=$(lb_ip)
  echo ">> 12 requests to http://$ip"
  for _ in $(seq 1 12); do
    curl -s --max-time 5 "http://$ip" | sed -e 's/<[^>]*>//g'
  done | sort | uniq -c
}

# ---------------------------------------------------------------- actions

deploy() {
  echo ">> Resource group, network and outbound access"
  az group create -n "$RG" -l "$LOC" -o none

  az network vnet create -g "$RG" -n vnet --address-prefix 10.0.0.0/16 \
    --subnet-name subnet --subnet-prefix 10.0.1.0/24 -o none

  # New Azure subnets have no default outbound internet access, so the private
  # backends need a NAT gateway to run apt and install nginx.
  az network public-ip create -g "$RG" -n nat-ip --sku Standard -o none
  az network nat gateway create -g "$RG" -n nat-gw --public-ip-addresses nat-ip \
    --idle-timeout 10 -o none
  az network vnet subnet update -g "$RG" --vnet-name vnet -n subnet \
    --nat-gateway nat-gw -o none

  echo ">> cloud-init files"
  cat > backend.yaml <<'EOF'
#cloud-config
package_update: true
packages: [nginx]
runcmd:
  - sh -c 'echo "<h1>Served by $(hostname)</h1>" > /var/www/html/index.nginx-debian.html'
EOF

  cat > lb.yaml <<'EOF'
#cloud-config
package_update: true
packages: [nginx]
EOF

  echo ">> Backend VMs (private only): $BACKENDS backends"
  for i in $(seq 1 "$BACKENDS"); do
    az vm create -g "$RG" -n "web$i" --image "$IMAGE" --size "$SIZE" \
      --vnet-name vnet --subnet subnet --private-ip-address "10.0.1.1$i" \
      --public-ip-address "" --nsg "" \
      --custom-data backend.yaml --admin-username "$ADMIN" --generate-ssh-keys \
      --no-wait -o none
  done

  echo ">> Load balancer VM (public IP)"
  az vm create -g "$RG" -n lb --image "$IMAGE" --size "$SIZE" \
    --vnet-name vnet --subnet subnet --private-ip-address 10.0.1.10 \
    --public-ip-sku Standard \
    --custom-data lb.yaml --admin-username "$ADMIN" --generate-ssh-keys -o none

  az vm open-port -g "$RG" -n lb --port 80 --priority 900 -o none

  echo ">> Waiting for the backend VMs to finish creating"
  for i in $(seq 1 "$BACKENDS"); do az vm wait -g "$RG" -n "web$i" --created; done

  apply_algo "$ALGO"

  local ip
  ip=$(lb_ip)
  wait_for_lb "$ip"
  run_test

  cat <<MSG

==================================================
 Load balancer ready:  http://$ip
 SSH to the LB:        ssh $ADMIN@$ip
 Change algorithm:     bash deploy.sh switch ip_hash
 Test distribution:    bash deploy.sh test
 Stop a backend:       az vm stop -g $RG -n web1
 Delete everything:    bash deploy.sh cleanup
==================================================
MSG
}

switch() {
  apply_algo "$ALGO"
  run_test
}

cleanup() {
  echo ">> Deleting resource group $RG (all VMs, disks, IPs, NAT gateway)..."
  az group delete -n "$RG" --yes --no-wait
  echo "Deletion started; it finishes in a few minutes."
}

case "$ACTION" in
  deploy)  deploy ;;
  switch)  switch ;;
  test)    run_test ;;
  cleanup) cleanup ;;
  rr|weighted|ip_hash|least_conn|backup)   # allow: bash deploy.sh ip_hash
    ALGO=$ACTION; deploy ;;
  *) echo "Usage: bash deploy.sh [deploy|switch|test|cleanup] [algorithm]"; exit 1 ;;
esac
