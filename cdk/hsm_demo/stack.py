"""HSM-Demo infrastructure.

VPC (2 AZ): public subnets for EC2 (egress only, no inbound from Internet; access via SSM),
isolated subnets for CloudHSM ENIs. CloudHSM itself has no CloudFormation resource,
so the cluster/HSM is created by scripts/01_create_cluster.sh using the outputs below.
"""
from aws_cdk import Stack, CfnOutput, aws_ec2 as ec2, aws_iam as iam
from constructs import Construct

USER_DATA = """#!/bin/bash
set -eux
dnf install -y nginx openssl jq git tar gzip
systemctl disable --now nginx || true
"""


class HsmDemoStack(Stack):
    def __init__(self, scope: Construct, cid: str, **kw) -> None:
        super().__init__(scope, cid, **kw)

        vpc = ec2.Vpc(self, "Vpc",
                      ip_addresses=ec2.IpAddresses.cidr("10.60.0.0/16"),
                      max_azs=2, nat_gateways=0,
                      subnet_configuration=[
                          ec2.SubnetConfiguration(name="public", subnet_type=ec2.SubnetType.PUBLIC, cidr_mask=24),
                          ec2.SubnetConfiguration(name="hsm", subnet_type=ec2.SubnetType.PRIVATE_ISOLATED, cidr_mask=24),
                      ])

        # Gateway SG: only the test client may reach 443/8443 (no 0.0.0.0/0)
        client_sg = ec2.SecurityGroup(self, "ClientSg", vpc=vpc, description="TLS test client")
        gw_sg = ec2.SecurityGroup(self, "GatewaySg", vpc=vpc, description="Nginx/Kong gateway (CloudHSM client)")
        for port in (443, 8443, 9443):  # 9443 = software-key baseline
            gw_sg.add_ingress_rule(client_sg, ec2.Port.tcp(port), f"TLS from client :{port}")

        role = iam.Role(self, "Ec2Role", assumed_by=iam.ServicePrincipal("ec2.amazonaws.com"),
                        managed_policies=[iam.ManagedPolicy.from_aws_managed_policy_name("AmazonSSMManagedInstanceCore")])
        role.add_to_policy(iam.PolicyStatement(
            actions=["cloudhsm:DescribeClusters", "acm-pca:IssueCertificate", "acm-pca:GetCertificate",
                     "acm-pca:GetCertificateAuthorityCertificate", "acm-pca:DescribeCertificateAuthority"],
            resources=["*"]))
        role.add_to_policy(iam.PolicyStatement(
            actions=["secretsmanager:GetSecretValue"],
            resources=[f"arn:aws:secretsmanager:{self.region}:{self.account}:secret:hsm-demo/*"]))

        ami = ec2.MachineImage.latest_amazon_linux2023()
        common = dict(vpc=vpc, vpc_subnets=ec2.SubnetSelection(subnet_type=ec2.SubnetType.PUBLIC),
                      machine_image=ami, role=role, associate_public_ip_address=True,
                      user_data=ec2.UserData.custom(USER_DATA), require_imdsv2=True,
                      block_devices=[ec2.BlockDevice(device_name="/dev/xvda",
                                                     volume=ec2.BlockDeviceVolume.ebs(20, encrypted=True))])
        gw = ec2.Instance(self, "Gateway", instance_type=ec2.InstanceType("c6i.xlarge"),
                          security_group=gw_sg, **common)
        client = ec2.Instance(self, "Client", instance_type=ec2.InstanceType("c6i.large"),
                              security_group=client_sg, **common)

        hsm_subnets = vpc.select_subnets(subnet_type=ec2.SubnetType.PRIVATE_ISOLATED).subnet_ids
        CfnOutput(self, "VpcId", value=vpc.vpc_id)
        CfnOutput(self, "HsmSubnetIds", value=",".join(hsm_subnets))
        CfnOutput(self, "GatewaySgId", value=gw_sg.security_group_id)
        CfnOutput(self, "GatewayInstanceId", value=gw.instance_id)
        CfnOutput(self, "GatewayPrivateIp", value=gw.instance_private_ip)
        CfnOutput(self, "ClientInstanceId", value=client.instance_id)
