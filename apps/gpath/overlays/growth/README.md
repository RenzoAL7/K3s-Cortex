# Growth Path

Web + API en el namespace `gpath`, con Deployments `gpath-web` y
`gpath-analyzer-api`, y Services estables `gpath` y `gpath-api`.
Las imágenes GHCR conservan sus direcciones existentes para no mover paquetes.

La página se sirve en `growpath.renzoaguilar.dev`. `gpath.tech` redirige ahí con un 301
(`redirect.yaml`) y solo conserva `/api`. No dejar vencer `gpath.tech`: hay enlaces ya
compartidos que dependen de esa redirección.

Es el overlay activo en producción. La CI de GPath publica las dos imágenes y abre
un PR con sus digests. Al fusionarlo, Argo CD aplica el cambio.
Revertir ese PR permite volver a la versión anterior.

La demo local en `../growth-demo` usa imágenes importadas, no publicadas. Es una
comprobación manual del runtime, NO una demostración de GitOps completado.
