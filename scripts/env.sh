# Common settings; values are read from CDK outputs, nothing account-specific is hard-coded.
export AWS_REGION=${HSM_DEMO_REGION:-us-east-1}   # explicit; ignore any inherited AWS_REGION
OUT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/outputs.json
o() { jq -r ".HsmDemoStack.$1" "$OUT"; }
export WORK=${WORK:-$HOME/hsm-demo-work}; mkdir -p "$WORK"
D=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)   # scripts dir
