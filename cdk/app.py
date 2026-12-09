#!/usr/bin/env python3
import aws_cdk as cdk
from hsm_demo.stack import HsmDemoStack

app = cdk.App()
HsmDemoStack(app, "HsmDemoStack",
             env=cdk.Environment(region=app.node.try_get_context("region") or "us-east-1"))
app.synth()
