import models.io.k8s.api.core.v1 as corev1
import models.io.upbound.dev.meta.v1alpha1 as metav1alpha1
import models.io.upbound.gcpm.compute.v1beta1 as computev1beta1
import models.io.upbound.gcpm.servicenetworking.v1beta1 as servicenetworkingv1beta1
import models.io.upbound.gcpm.sql.v1beta1 as sqlv1beta1
import models.io.upbound.platform.gcp.v1alpha1 as platformgcpv1alpha1

_xrUid = "4b713ce0-93de-5b78-8d59-0a2233b524fc"

_items = [
    metav1alpha1.CompositionTest{
        metadata.name: "test-postgres-instance"
        spec= {
            assertResources: [
                platformgcpv1alpha1.SQLInstance{
                    metadata = {
                        name = "test-postgres-instance"
                        namespace = "default"
                    }
                    spec = {
                        parameters = {
                            region = "us-west2"
                            engine = "postgres"
                            engineVersion = "13"
                            storageGB = 10
                            networkRef = {
                                id = "e2e-db-test-network"
                            }
                            passwordSecretRef = {
                                name = "postgresqlsecret"
                                key = "password"
                            }
                            managementPolicies = ["*"]
                            providerConfigName = "default"
                        }
                    }
                }
                sqlv1beta1.User{
                    metadata = {
                        labels = {
                            "crossplane.io/composite" = "test-postgres-instance"
                        }
                        annotations = {
                            "crossplane.io/external-name" = "upbounduser"
                        }
                    }
                    spec = {
                        managementPolicies = ["*"]
                        writeConnectionSecretToRef = {
                            name = "${_xrUid}-gcp-postgres-user"
                        }
                        forProvider = {
                            instanceSelector = {
                                matchControllerRef = True
                            }
                            passwordSecretRef = {
                                name = "postgresqlsecret"
                                key = "password"
                            }
                        }
                        providerConfigRef = {
                            kind = "ProviderConfig"
                            name = "default"
                        }
                    }
                }
            ]
            compositionPath: "apis/sqlinstances/composition.yaml"
            xrPath: "examples/postgres-xr.yaml"
            xrdPath: "apis/sqlinstances/definition.yaml"
            timeoutSeconds: 60
            validate: False
            observedResources = [
                sqlv1beta1.DatabaseInstance{
                    metadata = {
                        name = "test-postgres-instance-dbinstance"
                        annotations = {
                            "crossplane.io/composition-resource-name" = "DBInstance"
                        }
                        namespace = "default"
                    }
                    spec.forProvider.region = "us-west2"
                    status.atProvider.privateIpAddress = "10.205.0.2"
                }
            ]
        }
    }
]
# Deletion ordering: once the instance, the user and the database are observed,
# the instance is guarded by a Usage per dependent, so it is deleted last. Each
# observed resource has its own name, so each reference is shown to point at
# the right resource. The whole spec is asserted so no field can go missing.
_observedName = lambda resName: str -> str {
    "test-postgres-instance-{}".format(resName.lower())
}
_observedMeta = lambda resName: str -> any {
    {
        name = _observedName(resName)
        namespace = "default"
        annotations = {"crossplane.io/composition-resource-name" = resName}
    }
}
_usingResources = [
    {resName = "DatabaseUser", kind = "User"}
    {resName = "UpboundDatabase", kind = "Database"}
]

_items += [
    metav1alpha1.CompositionTest{
        metadata.name: "deletion-ordering-usages"
        spec = {
            compositionPath: "apis/sqlinstances/composition.yaml"
            xrPath: "examples/postgres-xr.yaml"
            xrdPath: "apis/sqlinstances/definition.yaml"
            timeoutSeconds: 60
            validate: False
            observedResources: [
                sqlv1beta1.DatabaseInstance{
                    metadata = _observedMeta("DBInstance")
                    spec.forProvider.region = "us-west2"
                    status.atProvider.privateIpAddress = "10.205.0.2"
                }
                sqlv1beta1.User{
                    metadata = _observedMeta("DatabaseUser")
                    spec.forProvider.instanceSelector.matchControllerRef = True
                }
                sqlv1beta1.Database{
                    metadata = _observedMeta("UpboundDatabase")
                    spec.forProvider.instanceSelector.matchControllerRef = True
                }
            ]
            # The loop variable isn't named `of` / `by`: KCL would resolve the
            # unquoted spec keys below to it.
            assertResources: [
                {
                    apiVersion = "protection.crossplane.io/v1beta1"
                    kind = "Usage"
                    metadata.annotations = {
                        "crossplane.io/composition-resource-name" = "usage-DBInstance-by-{}".format(user.resName)
                    }
                    spec = {
                        replayDeletion = True
                        reason = "DBInstance must stay until {} is deleted".format(user.resName)
                        "of" = {
                            apiVersion = "sql.gcp.m.upbound.io/v1beta1"
                            kind = "DatabaseInstance"
                            resourceRef = {name = _observedName("DBInstance")}
                        }
                        "by" = {
                            apiVersion = "sql.gcp.m.upbound.io/v1beta1"
                            kind = user.kind
                            resourceRef = {name = _observedName(user.resName)}
                        }
                    }
                }
                for user in _usingResources
            ]
        }
    }
]
items = _items
