#!/bin/bash
# Tear everything down (HSM → cluster → Private CA → secrets → CDK stack).
set -uo pipefail; source "$(dirname "$0")/env.sh"; cd "$WORK"
CID=$(cat cluster_id)
for h in $(aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].Hsms[].HsmId' --output text); do
  aws cloudhsmv2 delete-hsm --cluster-id $CID --hsm-id $h; done
until [ "$(aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'length(Clusters[0].Hsms)' --output text)" = 0 ]; do sleep 20; done
CSG=$(aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].SecurityGroup' --output text)
aws ec2 revoke-security-group-ingress --group-id $CSG --protocol tcp --port 2223-2225 --source-group $(o GatewaySgId) || true
aws cloudhsmv2 delete-cluster --cluster-id $CID
until [ "$(aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].State' --output text)" = DELETED ]; do sleep 20; done
aws acm-pca update-certificate-authority --certificate-authority-arn $(cat ca_arn) --status DISABLED
aws acm-pca delete-certificate-authority --certificate-authority-arn $(cat ca_arn) --permanent-deletion-time-in-days 7
for s in admin cu; do aws secretsmanager delete-secret --secret-id hsm-demo/$s --force-delete-without-recovery; done
aws ec2 delete-security-group --group-id $CSG || true
cd "$(dirname "$0")/../cdk" && npx -y aws-cdk@latest destroy --force
