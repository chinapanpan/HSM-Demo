#!/bin/bash
# Create a CloudHSM cluster (hsm2m.medium, FIPS mode) + 1 HSM in the isolated subnets.
set -euo pipefail; source "$(dirname "$0")/env.sh"
SUBNETS=$(o HsmSubnetIds | tr ',' ' ')
CID=$(aws cloudhsmv2 create-cluster --hsm-type hsm2m.medium --mode FIPS --subnet-ids $SUBNETS \
      --tag-list Key=Name,Value=hsm-demo --query Cluster.ClusterId --output text)
echo "$CID" > "$WORK/cluster_id"; echo "cluster=$CID"
until [ "$(aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].State' --output text)" = UNINITIALIZED ]; do sleep 20; done
# HSM capacity differs per AZ: try each subnet's AZ until one succeeds
for S in $SUBNETS; do
  AZ=$(aws ec2 describe-subnets --subnet-ids $S --query 'Subnets[0].AvailabilityZone' --output text)
  aws cloudhsmv2 create-hsm --cluster-id $CID --availability-zone $AZ && break || echo "no capacity in $AZ, trying next"
done
until [ "$(aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].Hsms[0].State' --output text)" = ACTIVE ]; do sleep 30; done
aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].Hsms[0].EniIp' --output text > "$WORK/hsm_ip"
# allow gateway SG -> cluster SG on 2223-2225 (SG reference, never 0.0.0.0/0)
CSG=$(aws cloudhsmv2 describe-clusters --filters clusterIds=$CID --query 'Clusters[0].SecurityGroup' --output text)
aws ec2 authorize-security-group-ingress --group-id $CSG --protocol tcp --port 2223-2225 --source-group $(o GatewaySgId) >/dev/null
echo "HSM ENI IP: $(cat $WORK/hsm_ip); cluster SG: $CSG"
