# Dark Factory

Dark Factory, `dark-factory.lan.chill-town.de` (`lan` listener). Two Argo CD Applications read this directory tree:

- `dark-factory-db` (`db/`): the CloudNativePG cluster, its ExternalSecrets, the dump CronJob with its claim, and the network policies that the
  schema migration hook needs on its first run.
- `dark-factory` (this directory): `rendered.yaml`, the chart pinned in `chart.txt` rendered with `values.yaml`; the kustomize patches in
  `kustomization.yaml`; ExternalSecrets, network policies and the route.

`LICENSE` and `NOTICE` belong to the vendored render; `NOTICE` names the release, the chart pin and the modifications.

## Render

```sh
helm pull oci://ghcr.io/prskr/dark-factory/charts/dark-factory --version <version>
docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$PWD:/work" -w /work \
  alpine/helm:4.3.3@sha256:7a67b35df96f2ebc295072d4748a82853224c8ea70eed5aaddc107482d0589ba \
  template dark-factory dark-factory-<version>.tgz -n dark-factory --kube-version 1.37.2 -f values.yaml > rendered.yaml
```

The digest of the pulled chart is the one in `chart.txt`. A chart update changes `chart.txt`, `rendered.yaml` and `NOTICE` together.
