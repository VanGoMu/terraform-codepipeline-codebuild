account_id         = "__ACCOUNT_ID__"
region             = "__REGION__"
environment        = "dev"
vpc_id             = "__VPC_ID__"
private_subnet_ids = [__SUBNET_IDS__]

# Solo los usa platform/pipeline
repository     = "__REPOSITORY__"
connection_arn = "__CONNECTION_ARN__"
stacks         = ["stacks/app", "platform/pipeline"] # un pipeline por stack; el segundo se actualiza a si mismo
