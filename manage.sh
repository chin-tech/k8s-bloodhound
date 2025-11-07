#!/usr/bin/env bash

# --- CONFIGURATION & ENV VARS ---
BASEDIR=$(dirname "$0")

# Set the Minikube IP explicitly for the final route command
MINIKUBE_IP=$(minikube ip)
EXTERNAL_IP="192.168.49.200" # Use the fixed MetalLB IP

# --- TEARDOWN FUNCTION ---
teardown() {
    echo -e "\n[!] Tearing down the environment..."

    # 1. Delete Application Resources
    echo "[+] Deleting BloodHound application resources..."
    kubectl delete -f $BASEDIR/applications/bloodhound/ || true

    # 2. Helm Uninstall Infrastructure (Reverse Order)
    echo "[+] Deleting Helm Releases (Traefik, MetalLB, Cert-Manager)..."
    helm uninstall traefik -n traefik 2>/dev/null || true
    helm uninstall metallb -n metallb-system 2>/dev/null || true
    helm uninstall cert-manager -n cert-manager 2>/dev/null || true
    
    # 3. Clean up final resources (CRDs/Secrets)
    kubectl delete secret cloudflare-api-token-secret -n cert-manager 2>/dev/null || true
    kubectl delete clusterissuer cloudflare-cluster-issuer 2>/dev/null || true
    
    echo "Cleanup complete."
}

# --- INSTALLATION FUNCTION ---
install() {

    # CF_API_TOKEN should be exported in your shell: export CF_API_TOKEN="..."
    if [ -z "$CF_API_TOKEN" ]; then
        echo "ERROR: CF_API_TOKEN environment variable is not set."
        exit 1
    fi
    echo -e "\n[!] Installing core infrastructure..."
    
    # 1. Cert-Manager Installation (CRDs included)
    # The --set installCRDs=true ensures no manual CRD steps are needed
    echo "[+] Installing Cert-Manager..."
    helm install cert-manager jetstack/cert-manager \
      --namespace cert-manager --create-namespace \
      --set installCRDs=true \
      --set prometheus.enabled=false \
      --wait

    # 2. MetalLB Installation and Configuration
    echo "[+] Installing MetalLB and applying IP Address Pool..."
    helm install metallb metallb/metallb -n metallb-system --wait
    kubectl apply -f $BASEDIR/infra/metallb/ # Applies ip-pool.yaml and l2advertisement.yaml (CRDs must be installed)

    # 3. Traefik Installation
    echo "[+] Installing Traefik Ingress Controller..."
    helm install traefik traefik/traefik -n traefik -f $BASEDIR/infra/ingress-traefik/traefik-values.yaml --wait

    # 4. Apply Cloudflare Secret and ClusterIssuer
    echo "[+] Applying Cloudflare Secret and ClusterIssuer..."
    # Correct way to create Secret from shell variable, avoiding YAML template issues
    kubectl create secret generic cloudflare-api-token-secret \
        --namespace cert-manager \
        --from-literal=api-token="$CF_API_TOKEN" --dry-run=client -o yaml | kubectl apply -f -
    
    kubectl apply -f $BASEDIR/infra/cert-manager/ # Applies ClusterIssuer YAML

    # 5. Application Deployment (BloodHound)
    echo "[+] Deploying BloodHound application resources..."
    kubectl apply -f $BASEDIR/applications/bloodhound

    # 6. Final Routing Fix (Using the fixed IP)
    echo "[+] Fixing host route for MetalLB IP ($EXTERNAL_IP)..."
    # Use sudo -E to run with privileges while preserving the correct Minikube profile
    sudo ip route add $EXTERNAL_IP/32 via $MINIKUBE_IP
    
    echo "Deployment finished. Starting wait loop."
}

# --- WAIT AND VERIFY ---
verify() {
    echo -e "\n[+] Waiting for certificate issuance and Traefik IP advertisement..."
    timeout=120
    while [[ $timeout -gt 1 ]]; do
      # Use an error check for the certificate SECRET existence and the IP status
      SECRET_EXISTS=$(kubectl get secret bloodhound-certificate-secret -n bloodhound 2>/dev/null)
      IP_ASSIGNED=$(kubectl get service traefik -n traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
      
      if [[ -n "$SECRET_EXISTS" && "$IP_ASSIGNED" == "$EXTERNAL_IP" ]]; then
          # Check certificate status only after the secret is there
          CERT_STATUS=$(kubectl get certificate bloodhound-ingress-route -n bloodhound -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
          
          if [[ "$CERT_STATUS" == "True" ]]; then
             echo -e "\n[SUCCESS] Certificate is READY and IP is assigned."
             echo -e "\nAccess your application at: https://blood.chin-tech.org (IP: $EXTERNAL_IP)"
             return 0
          fi
      fi
      
      echo -n "."
      sleep 5
      timeout=$((timeout - 5))
    done
    
    echo -e "\n[FAILURE] Timeout reached. Check certificate status and Traefik logs."
    return 1
}

# --- EXECUTION ---
case "$1" in
    teardown)
        teardown
        ;;
    rebuild)
        teardown
        install
        verify
        ;;
    *)
        echo "Usage: $0 {install|teardown|rebuild}"
        echo "Running 'install' by default..."
        install
        verify
        ;;
esac
