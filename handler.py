"""
POC 6 — Shopping Cart CRUD Lambda (Python)

One Lambda handles all routes from API Gateway HTTP API.
We dispatch on event['routeKey'] and call the right DynamoDB operation.

Routes:
    GET    /carts/{userId}                    → list all carts for a user
    GET    /carts/{userId}/{cartId}           → get one specific cart
    PUT    /carts/{userId}/{cartId}           → create or replace a cart
    POST   /carts/{userId}/{cartId}/items     → append an item to a cart
    DELETE /carts/{userId}/{cartId}           → delete a cart

NOTE: boto3 is bundled in the Python Lambda runtime — no requirements.txt,
no pip install, no zip with site-packages. The handler is one file.
"""
import json
import os
import time
import logging
from decimal import Decimal

import boto3
from botocore.exceptions import ClientError

logger = logging.getLogger()
logger.setLevel(logging.INFO)

TABLE = os.environ['TABLE_NAME']
dynamo = boto3.resource('dynamodb').Table(TABLE)


# ─── Helpers ──────────────────────────────────────────────────
class DecimalEncoder(json.JSONEncoder):
    """DynamoDB returns numbers as Decimal — JSON can't serialize them."""
    def default(self, obj):
        if isinstance(obj, Decimal):
            return float(obj) if obj % 1 else int(obj)
        return super().default(obj)


def respond(status, body):
    return {
        'statusCode': status,
        'headers': {'Content-Type': 'application/json'},
        'body': json.dumps(body, cls=DecimalEncoder),
    }


def parse_body(event):
    raw = event.get('body') or '{}'
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return {}


# ─── Lambda Handler ───────────────────────────────────────────
def handler(event, context):
    logger.info(json.dumps({'msg': 'request', 'route': event.get('routeKey')}))

    route = event.get('routeKey', '')
    path  = event.get('pathParameters') or {}
    user_id = path.get('userId')
    cart_id = path.get('cartId')

    try:
        # ── GET /carts/{userId} — list all carts for a user ──
        if route == 'GET /carts/{userId}':
            # Query by partition key returns all items with that PK.
            # Items come back in sort key (cartId) order. Use
            # ScanIndexForward=False to reverse it.
            result = dynamo.query(
                KeyConditionExpression='userId = :uid',
                ExpressionAttributeValues={':uid': user_id},
            )
            return respond(200, {'items': result['Items'], 'count': result['Count']})

        # ── GET /carts/{userId}/{cartId} — get one cart ──────
        if route == 'GET /carts/{userId}/{cartId}':
            # GetItem on PK+SK = the fastest possible DynamoDB read
            result = dynamo.get_item(Key={'userId': user_id, 'cartId': cart_id})
            if 'Item' not in result:
                return respond(404, {'error': 'cart not found'})
            return respond(200, result['Item'])

        # ── PUT /carts/{userId}/{cartId} — create or replace ─
        if route == 'PUT /carts/{userId}/{cartId}':
            body = parse_body(event)
            now = int(time.time())
            # TTL is a Unix epoch in SECONDS (not millis).
            # DynamoDB silently deletes items with expiresAt in the past
            # (within ~48 hours, eventually consistent — not guaranteed instant).
            expires_at = now + (7 * 86400)

            item = {
                'userId':    user_id,
                'cartId':    cart_id,
                'items':     body.get('items', []),
                # Decimals because DynamoDB doesn't accept floats from boto3
                'total':     Decimal(str(body.get('total', 0))),
                'updatedAt': body.get('updatedAt') or _iso_now(),
                'expiresAt': expires_at,
            }
            dynamo.put_item(Item=item)
            return respond(201, {'created': True, 'item': item})

        # ── POST /carts/{userId}/{cartId}/items — add an item ─
        # Demonstrates UpdateItem with list_append — atomic on DynamoDB's side.
        # No race condition: two simultaneous appends both succeed.
        if route == 'POST /carts/{userId}/{cartId}/items':
            body = parse_body(event)
            new_item = {
                'sku':   body.get('sku', 'unknown'),
                'qty':   body.get('qty', 1),
                'price': Decimal(str(body.get('price', 0))),
            }
            try:
                result = dynamo.update_item(
                    Key={'userId': user_id, 'cartId': cart_id},
                    # list_append needs an existing list — if_not_exists makes it safe
                    UpdateExpression=(
                        'SET #items = list_append(if_not_exists(#items, :empty), :new), '
                        '    updatedAt = :now'
                    ),
                    ExpressionAttributeNames={'#items': 'items'},
                    ExpressionAttributeValues={
                        ':new':   [new_item],
                        ':empty': [],
                        ':now':   _iso_now(),
                    },
                    # Only allow append if cart exists (returns error otherwise)
                    ConditionExpression='attribute_exists(userId)',
                    ReturnValues='ALL_NEW',
                )
                return respond(200, result['Attributes'])
            except ClientError as e:
                if e.response['Error']['Code'] == 'ConditionalCheckFailedException':
                    return respond(404, {'error': 'cart does not exist'})
                raise

        # ── DELETE /carts/{userId}/{cartId} ──────────────────
        if route == 'DELETE /carts/{userId}/{cartId}':
            dynamo.delete_item(Key={'userId': user_id, 'cartId': cart_id})
            return respond(204, {})

        return respond(404, {'error': f'unknown route: {route}'})

    except Exception as e:
        logger.exception('handler failed')
        return respond(500, {'error': str(e)})


def _iso_now():
    from datetime import datetime, timezone
    return datetime.now(timezone.utc).isoformat()
