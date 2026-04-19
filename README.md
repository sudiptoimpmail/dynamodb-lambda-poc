# POC 6 — DynamoDB + Lambda + API Gateway (Standalone)

Self-contained. DynamoDB shopping cart with Python Lambda CRUD behind API
Gateway. **No VPC, no containers**. Fastest POC in the series.

## What you'll learn
- Single-table design — the DynamoDB mental shift
- Composite keys (PK + SK) — one query returns related items
- GSI (Global Secondary Index) — query by non-key attributes
- TTL — automatic expiry for ephemeral data (sessions, carts)
- Conditional writes — atomic updates without race conditions
- When DynamoDB beats SQL, and when it doesn't

## Prerequisites
- `aws` CLI v2
- `jq` for nicer output (optional)
- That's it — no Docker, no kubectl, no Node, no Python install

## Quick start

```bash
# 1. Deploy — really takes about 30 seconds
terraform init
terraform apply

# 2. Save outputs
export AWS_REGION=us-east-2
export API=$(terraform output -raw api_url)
export TABLE=$(terraform output -raw table_name)
export LOG_GROUP=$(terraform output -raw log_group)

# 3. Try all 5 endpoints

# Create a cart (PUT)
curl -X PUT $API/carts/alice/active \
  -H 'Content-Type: application/json' \
  -d '{"items":[{"sku":"WIDGET-1","qty":2,"price":9.99}],"total":19.98}'

# Get the cart back (GET single)
curl $API/carts/alice/active | jq

# Add an item (POST — uses UpdateExpression with list_append)
curl -X POST $API/carts/alice/active/items \
  -H 'Content-Type: application/json' \
  -d '{"sku":"GADGET-2","qty":1,"price":29.99}'

# Make a second cart for alice
curl -X PUT $API/carts/alice/saved-1 \
  -H 'Content-Type: application/json' \
  -d '{"items":[{"sku":"BOOK","qty":1,"price":15}]}'

# List ALL alice's carts (GET — Query by PK)
curl $API/carts/alice | jq

# Delete a cart
curl -X DELETE $API/carts/alice/saved-1
```

## Update the Lambda code

```bash
# Edit lambda/handler.py, then:
terraform apply
# Terraform sees the file hash changed, re-zips, re-uploads. ~10 sec.
```

## Tail logs

```bash
aws logs tail $LOG_GROUP --follow --region $AWS_REGION
```

## Cost
**~$0/hr.** PAY_PER_REQUEST DynamoDB and Lambda are free at POC volumes.
API Gateway HTTP API is $1 per million requests — you'll spend pennies.
For a 2hr learning session you might reach $0.05.

## Destroy

```bash
terraform destroy
# ~10 seconds. Nothing to wait for.
```

## See also
- `poc6-dynamodb.html` — full walkthrough with theory, console
  exploration, simulations, and the DAX caching appendix
