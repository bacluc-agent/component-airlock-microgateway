// main template for airlock-microgateway
local kube = import 'kube-ssa-compat.libsonnet';
local gw = import 'lib/airlock-microgateway-operator.libsonnet';
local com = import 'lib/commodore.libjsonnet';
local kap = import 'lib/kapitan.libjsonnet';
local redisSecretSync = import 'lib/redis-secret-sync.libsonnet';

local inv = kap.inventory();

// The hiera parameters for the component
local params = inv.parameters.airlock_microgateway;
local has_cilium = std.member(inv.applications, 'cilium');

local metadataNamespace(name) = {
  metadata: {
    namespace: name,
  },
};

local has(obj, field) = obj != null && std.objectHas(obj, field) && obj[field] != null;

// main template for airlock-microgateway
local httpRoute(name='') = {
  apiVersion: 'gateway.networking.k8s.io/v1',
  kind: 'HTTPRoute',
  metadata: {
    namespace: name,
    name: name,
  },
  spec: {},
};

local pdb(name='') = {
  apiVersion: 'policy/v1',
  kind: 'PodDisruptionBudget',
  metadata: {
    namespace: name,
    name: name,
  },
};

local egressNetpol(name='') = {
  apiVersion: 'networking.k8s.io/v1',
  kind: 'NetworkPolicy',
  metadata: {
    namespace: name,
    name: name,
  },
};

local namespaces = {
  ['%s/Namespace' % instance.key]: kube.Namespace(instance.key) {
    metadata+: {
      labels+: { 'openshift.io/cluster-monitoring': 'true' },
    },
  } + {
    metadata+: {
      labels+: com.makeMergeable(params.default.namespace.labels),
      annotations: com.makeMergeable(params.default.namespace.annotations),
    },
  }
  for instance in std.objectKeysValues(params.instances)
  if instance.value != null
};

// The final name of a resource, in precedence order: the instance's
// <field>.metadata.name override, then default.<field>.metadata.name,
// then the hyphenated instance name. Sole string-keyed helper; callers
// pass the field name explicitly.
local resourceName(field, name) =
  if has(params.instances[name], field)
     && has(params.instances[name][field], 'metadata')
     && has(params.instances[name][field].metadata, 'name')
  then params.instances[name][field].metadata.name
  else if has(params.default, field)
          && has(params.default[field], 'metadata')
          && has(params.default[field].metadata, 'name')
  then params.default[field].metadata.name
  else kube.hyphenate(name);

local CiliumNetworkPolicy = {
  apiVersion: 'cilium.io/v2',
  kind: 'CiliumNetworkPolicy',
};

local GatewayCNPEgress(namespace, gatewayName) =
  CiliumNetworkPolicy {
    metadata: {
      name: 'internal-dns-egress',
      namespace: namespace,
    },
    spec: {
      endpointSelector: {
        matchLabels: {
          'gateway.networking.k8s.io/gateway-name': gatewayName,
          'microgateway.airlock.com/managedBy': params.operatorNamespace,
        },
      },
      egress: [
        {
          toEndpoints: [
            {
              matchLabels: {
                'dns.operator.openshift.io/daemonset-dns': 'default',
                'k8s:io.kubernetes.pod.namespace': 'openshift-dns',
              },
            },
          ],
          toPorts: [
            {
              ports: [
                {
                  port: '5353',
                  protocol: 'UDP',
                },
              ],
              rules: {
                dns: [
                  {
                    matchPattern: '*',
                  },
                ],
              },
            },
          ],
        },
      ],
    },
  };

local GatewayCNPIngress(namespace, gatewayName) =
  CiliumNetworkPolicy {
    metadata: {
      name: 'allow-ingress-world',
      namespace: namespace,
    },
    spec: {
      endpointSelector: {
        matchLabels: {
          'gateway.networking.k8s.io/gateway-name': gatewayName,
          'microgateway.airlock.com/managedBy': params.operatorNamespace,
        },
      },
      ingress: [
        {
          fromEntities: [ 'world' ],
        },
      ],
    },
  };

local toFiles(objects) = {
  ['%s/%s-%s' % [ object.metadata.namespace, object.kind, object.metadata.name ]]: object
  for object in objects
};

// Fill in the derived Gateway name for each parentRef that doesn't set one.
local withGatewayRefs(route, gatewayName) =
  if has(route, 'spec') && has(route.spec, 'parentRefs') then
    route {
      spec+: {
        parentRefs: [
          ref + (if has(ref, 'name') then {} else { name: gatewayName })
          for ref in route.spec.parentRefs
        ],
      },
    }
  else
    route;

// Merge order (last wins): generator, default+namespace, derived values, instance params.
// Each resource type has its own explicit helper so the generation is transparent
// (no string-dispatched or generic merge wrapper for resources; the only
// string-keyed helper is resourceName above, used solely to resolve derived
// names); derived cross-references are inlined per type and explicit instance
// params still win via the final mergePatch.
// Exception: httpRedirectResource's parentRef fill (withGatewayRefs) runs after the
// instance mergePatch at the call site below, because mergePatch replaces the
// parentRefs array wholesale -- a pre-merge fill would be lost when an instance
// sets parentRefs. The fill only adds `name` when absent, so an explicit name wins.
local gatewayResource(name) =
  std.mergePatch(
    std.mergePatch(
      gw.Gateway(kube.hyphenate(name)) + com.makeMergeable(
        if has(params.default, 'gateway')
        then std.mergePatch(params.default.gateway, metadataNamespace(name))
        else metadataNamespace(name)
      ),
      {
        spec: {
          infrastructure: {
            parametersRef: {
              group: 'microgateway.airlock.com',
              kind: 'GatewayParameters',
              name: resourceName('gatewayParameters', name),
            },
          },
        },
      }
    ),
    if has(params.instances[name], 'gateway') then params.instances[name].gateway else {}
  );

local gatewayParametersResource(name) =
  std.mergePatch(
    std.mergePatch(
      gw.GatewayParameters(kube.hyphenate(name)) + com.makeMergeable(
        if has(params.default, 'gatewayParameters')
        then std.mergePatch(params.default.gatewayParameters, metadataNamespace(name))
        else metadataNamespace(name)
      ),
      {
        spec: {
          defaults: {
            sessionHandlingRef: {
              name: resourceName('sessionHandling', name),
            },
          },
        },
      }
    ),
    if has(params.instances[name], 'gatewayParameters') then params.instances[name].gatewayParameters else {}
  );

local httpRedirectResource(name) =
  std.mergePatch(
    httpRoute(kube.hyphenate(name)) + com.makeMergeable(
      if has(params.default, 'httpRedirect')
      then std.mergePatch(params.default.httpRedirect, metadataNamespace(name))
      else metadataNamespace(name)
    ),
    if has(params.instances[name], 'httpRedirect') then params.instances[name].httpRedirect else {}
  );

local pdbResource(name, gatewayName) =
  std.mergePatch(
    std.mergePatch(
      pdb(kube.hyphenate(name)) + com.makeMergeable(
        if has(params.default, 'pdb')
        then std.mergePatch(params.default.pdb, metadataNamespace(name))
        else metadataNamespace(name)
      ),
      {
        metadata: {
          labels: {
            'gateway.networking.k8s.io/gateway-name': gatewayName,
          },
        },
        spec: {
          selector: {
            matchLabels: {
              'gateway.networking.k8s.io/gateway-name': gatewayName,
            },
          },
        },
      }
    ),
    if has(params.instances[name], 'pdb') then params.instances[name].pdb else {}
  );

local egressNetpolResource(name, gatewayName) =
  std.mergePatch(
    std.mergePatch(
      egressNetpol(kube.hyphenate(name)) + com.makeMergeable(
        if has(params.default, 'egressNetpol')
        then std.mergePatch(params.default.egressNetpol, metadataNamespace(name))
        else metadataNamespace(name)
      ),
      {
        spec: {
          podSelector: {
            matchLabels: {
              'gateway.networking.k8s.io/gateway-name': gatewayName,
            },
          },
        },
      }
    ),
    if has(params.instances[name], 'egressNetpol') then params.instances[name].egressNetpol else {}
  );

local sessionHandlingResource(name) =
  std.mergePatch(
    std.mergePatch(
      gw.SessionHandling(kube.hyphenate(name)) + com.makeMergeable(
        if has(params.default, 'sessionHandling')
        then std.mergePatch(params.default.sessionHandling, metadataNamespace(name))
        else metadataNamespace(name)
      ),
      {
        spec: {
          persistence: {
            redisProviderRef: {
              name: resourceName('redisProvider', name),
            },
          },
        },
      }
    ),
    if has(params.instances[name], 'sessionHandling') then params.instances[name].sessionHandling else {}
  );

local redisProviderResource(name) =
  std.mergePatch(
    gw.RedisProvider(kube.hyphenate(name)) + com.makeMergeable(
      if has(params.default, 'redisProvider')
      then std.mergePatch(params.default.redisProvider, metadataNamespace(name))
      else metadataNamespace(name)
    ),
    if has(params.instances[name], 'redisProvider') then params.instances[name].redisProvider else {}
  );

// All per-instance resources, generated in an instance-outer loop
local instanceResources = std.flatMap(
  function(instance)
    local name = instance.key;
    local gatewayName = resourceName('gateway', name);
    [
      gatewayResource(name),
      gatewayParametersResource(name),
      withGatewayRefs(httpRedirectResource(name), gatewayName),
      pdbResource(name, gatewayName),
      egressNetpolResource(name, gatewayName),
      sessionHandlingResource(name),
      redisProviderResource(name),
    ] + (if has_cilium then [
           GatewayCNPIngress(name, gatewayName),
           GatewayCNPEgress(name, gatewayName),
         ] else []) + redisSecretSync.resources(name),
  std.filter(function(instance) instance.value != null, std.objectKeysValues(params.instances))
);

// Define outputs below
toFiles(instanceResources) +
namespaces
+ (import 'custom-responses.jsonnet')
+ (import 'lib/debug.jsonnet')
