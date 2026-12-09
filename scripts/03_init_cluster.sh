#!/bin/bash
# Initialize the cluster: sign the HSM cluster CSR with a *local* OpenSSL root (cluster trust anchor;
# unrelated to the TLS cert CA), then on the gateway: configure CLI, activate (admin pw), create crypto-user.
# Passwords are generated here and stored in Secrets Manager (hsm-demo/admin, hsm-demo/cu) — never in git.
set -euo pipefail; source "$(dirname "$0")/env.sh"; cd "$WORK"
CID=$(cat cluster_id); HSM_IP=$(cat hsm_ip); GW=$(o GatewayInstanceId);
STATE=$(aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].State' --output text)
if [ "$STATE" = UNINITIALIZED ]; then
aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].Certificates.ClusterCsr' --output text > cluster.csr
[ -f customerCA.key ] || openssl genrsa -aes256 -passout file:<(openssl rand -hex 16 | tee customerCA.pass) -out customerCA.key 2048
openssl req -new -x509 -days 3652 -key customerCA.key -passin file:customerCA.pass -out customerCA.crt -subj "/CN=HSM-Demo Cluster Trust Anchor"
openssl x509 -req -days 3652 -in cluster.csr -CA customerCA.crt -CAkey customerCA.key -passin file:customerCA.pass -CAcreateserial -out cluster_signed.crt
aws cloudhsmv2 initialize-cluster --cluster-id $CID --signed-cert file://cluster_signed.crt --trust-anchor file://customerCA.crt
until [ "$(aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].State' --output text)" = INITIALIZED ]; do sleep 15; done
fi
echo "cluster state: $(aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].State' --output text)"
for s in admin cu; do
  aws secretsmanager describe-secret --secret-id hsm-demo/$s >/dev/null 2>&1 || \
  aws secretsmanager create-secret --name hsm-demo/$s --secret-string "$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 20)" >/dev/null
done
# remote part: trust anchor + bootstrap + activate + CU
cat > remote_init.sh <<R
set -euo pipefail
export AWS_REGION=$AWS_REGION
echo '$(base64 -w0 customerCA.crt)' | base64 -d > /opt/cloudhsm/etc/customerCA.crt
/opt/cloudhsm/bin/configure-cli -a $HSM_IP
/opt/cloudhsm/bin/configure-cli --disable-key-availability-check
/opt/cloudhsm/bin/configure-openssl-provider -a $HSM_IP
/opt/cloudhsm/bin/configure-openssl-provider --disable-key-availability-check
/opt/cloudhsm/bin/configure-dyn -a $HSM_IP
/opt/cloudhsm/bin/configure-dyn --disable-key-availability-check
ADMIN=\$(aws secretsmanager get-secret-value --secret-id hsm-demo/admin --query SecretString --output text)
CU=\$(aws secretsmanager get-secret-value --secret-id hsm-demo/cu --query SecretString --output text)
/opt/cloudhsm/bin/cloudhsm-cli cluster activate --password "\$ADMIN"
CLOUDHSM_ROLE=admin CLOUDHSM_PIN="admin:\$ADMIN" /opt/cloudhsm/bin/cloudhsm-cli user create --username tlscu --role crypto-user --password "\$CU"
CLOUDHSM_ROLE=admin CLOUDHSM_PIN="admin:\$ADMIN" /opt/cloudhsm/bin/cloudhsm-cli user list
R
"$D/ssm_run.sh" $GW remote_init.sh 300
