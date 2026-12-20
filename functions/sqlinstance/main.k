import base64
import models.io.k8s.api.core.v1 as corev1
import models.io.upbound.gcpm.compute.v1beta1 as computev1beta1
import models.io.upbound.gcpm.servicenetworking.v1beta1 as servicenetworkingv1beta1
import models.io.upbound.gcpm.sql.v1beta1 as sqlv1beta1
import models.io.upbound.platform.gcp.v1alpha1 as platformgcpv1alpha1

# Reconstruct only the fields we use. Spreading the full observed XR fails schema
# coercion because v2 populates spec.crossplane.resourceRefs[].namespace, which the
# generated SQLInstance model's resourceRefs item schema does not declare.
_oxr = option("params").oxr
oxr = platformgcpv1alpha1.SQLInstance{
    metadata = _oxr.metadata
    spec.parameters = _oxr.spec.parameters
}
_ocds = option("params").ocds
params = oxr.spec.parameters
providerConfigRefName = params.providerConfigName or "default"

_metadata = lambda name: str -> any {
    {
        annotations = {"krm.kcl.dev/composition-resource-name" = name}
    }
}

_defaults = {
    managementPolicies = params.managementPolicies or ["*"]
    if providerConfigRefName:
        providerConfigRef = {
            kind = "ProviderConfig"
            name = providerConfigRefName
        }
}

_connection_secret_name = lambda suffix: str -> str {
    _uid = oxr.metadata.uid if oxr.metadata?.uid else oxr.metadata.name
    "{}-gcp-{}-{}".format(_uid, params.engine, suffix)
}

# Check if DBInstance is actually running before creating dependent resources.
# privateIpAddress is only populated once GCP reports the instance as RUNNABLE,
# which is later than Crossplane's Ready=True condition.
_dbInstanceResource = _ocds["DBInstance"] if _ocds and "DBInstance" in _ocds else None
_dbInstanceReady = (_dbInstanceResource?.Resource?.status?.atProvider?.privateIpAddress or "") != ""

# Safety: keep dependent resources if they already exist (prevent accidental deletion)
_dbUserExists = "DatabaseUser" in _ocds if _ocds else False
_dbExists = "UpboundDatabase" in _ocds if _ocds else False

# Manual Secret composition for v2 (replaces CompositeConnectionDetails)
_connection_secret = corev1.Secret{
    metadata = _metadata("connection-secret") | {
        name = "{}-connection".format(oxr.metadata.name)
        namespace = oxr.metadata.namespace
        labels = {
            "crossplane.io/composite" = oxr.metadata.name
        }
    }
    type = "connection.crossplane.io/v1alpha1"
    if "DBInstance" in _ocds and "DatabaseUser" in _ocds:
        data = {
            # Base64-encode values from status (not from ConnectionDetails)
            host = base64.encode(_ocds["DBInstance"].Resource?.status?.atProvider?.privateIpAddress or "")
            serverCACertificateCert = base64.encode(_ocds["DBInstance"].Resource?.status?.atProvider?.serverCaCert?[0]?.cert or "")
            username = base64.encode("upbounduser")
            # Password comes pre-encoded from managed resource's connection secret
            password = _ocds["DatabaseUser"].ConnectionDetails?.password or ""
        }
    else:
        data = {}
}

_items = [
    computev1beta1.GlobalAddress{
        metadata = _metadata("PrivateIPAddress")
        spec = _defaults | {
            forProvider = {
                address = "10.205.0.0"
                addressType = "INTERNAL"
                prefixLength = 16
                purpose = "VPC_PEERING"
                networkSelector = {
                    matchLabels = {
                        "networks.gcp.platform.upbound.io/network-id" = params.networkRef.id
                    }
                }
            }
        }
    }
    servicenetworkingv1beta1.Connection{
        metadata = _metadata("PrivateConnection")
        spec = _defaults | {
            forProvider = {
                reservedPeeringRangesSelector = {
                    matchControllerRef = True
                }
                service = "servicenetworking.googleapis.com"
                updateOnCreationFail = True
                networkSelector = {
                    matchLabels = {
                        "networks.gcp.platform.upbound.io/network-id" = params.networkRef.id
                    }
                }
            }
        }
    }
    sqlv1beta1.DatabaseInstance{
        metadata = _metadata("DBInstance")
        spec = _defaults | {
            forProvider = {
                region = params.region
                deletionProtection = False
                databaseVersion = "{}_{}".format(params.engine, params.engineVersion).upper()
                settings = {
                    diskSize = params.storageGB
                    tier = "db-f1-micro"
                    ipConfiguration = {
                        ipv4Enabled = False
                        privateNetworkRef = {
                            name = params.networkRef.id
                            namespace = oxr.metadata.namespace
                        }
                    }
                }
            }
        }
    }
    if _dbInstanceReady or _dbUserExists:
        sqlv1beta1.User{
            metadata = _metadata("DatabaseUser") | {
                annotations = {
                    "crossplane.io/external-name" = "upbounduser"
                    "krm.kcl.dev/composition-resource-name" = "DatabaseUser"
                }
            }
            spec = _defaults | {
                writeConnectionSecretToRef = {
                    name = _connection_secret_name("user")
                }
                forProvider = {
                    instanceSelector = {
                        matchControllerRef = True
                    }
                    passwordSecretRef = {
                        name = params.passwordSecretRef.name
                        key = params.passwordSecretRef.key
                    }
                }
            }
        }

    if _dbInstanceReady or _dbExists:
        sqlv1beta1.Database{
            metadata = _metadata("UpboundDatabase") | {
                annotations = {
                    "crossplane.io/external-name" = "upbound"
                    "krm.kcl.dev/composition-resource-name" = "UpboundDatabase"
                }
            }
            spec = _defaults | {
                forProvider = {
                    instanceSelector = {
                        matchControllerRef = True
                    }
                }
            }
        }
    _connection_secret
]

# Deletion ordering: a Database or User can't observe (and so can't finish
# deleting) once its instance is gone, so keep the DatabaseInstance until both
# are deleted. Created once both sides exist.
_usageOf = {name = "DBInstance", apiVersion = "sql.gcp.m.upbound.io/v1beta1", kind = "DatabaseInstance"}
_usageBy = [
    {name = "DatabaseUser", apiVersion = "sql.gcp.m.upbound.io/v1beta1", kind = "User"}
    {name = "UpboundDatabase", apiVersion = "sql.gcp.m.upbound.io/v1beta1", kind = "Database"}
]
# The loop variable isn't named `of` / `by` and the keys are quoted: KCL resolves
# an unquoted dict key that matches a variable in scope to that variable's value.
_usage_items = [
    {
        apiVersion = "protection.crossplane.io/v1beta1"
        kind = "Usage"
        metadata = _metadata("usage-{}-by-{}".format(_usageOf.name, user.name))
        spec = {
            replayDeletion = True
            reason = "{} must stay until {} is deleted".format(_usageOf.name, user.name)
            "of" = {
                apiVersion = _usageOf.apiVersion
                kind = _usageOf.kind
                resourceRef = {name = _ocds[_usageOf.name].Resource.metadata.name}
            }
            "by" = {
                apiVersion = user.apiVersion
                kind = user.kind
                resourceRef = {name = _ocds[user.name].Resource.metadata.name}
            }
        }
    }
    for user in _usageBy if _ocds and _usageOf.name in _ocds and user.name in _ocds
]

items = _items + _usage_items
