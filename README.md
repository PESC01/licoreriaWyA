# Licorería W y A

Aplicación estática para publicar en Vercel. La autenticación y los datos compartidos usan Supabase; SQLite local queda únicamente para la descarga de respaldo del administrador.

## Preparar Supabase

1. Crea un proyecto en Supabase.
2. Ejecuta, en orden, las migraciones `202611300001_initial_setup.sql` a `202611300010_cash_open_reopen_activity.sql` de `supabase/migrations` en **SQL Editor**. Si ya aplicaste las migraciones 001–009, ejecuta solamente `202611300010_cash_open_reopen_activity.sql`; si aplicaste menos, ejecuta todas las que falten en orden.
3. En **Authentication → Users**, crea una cuenta con correo y contraseña para el administrador.
4. Asigna el rol administrador a esa cuenta desde SQL Editor:

   ```sql
   update public.profiles
   set role = 'admin'
   where id = (select id from auth.users where email = 'admin@tu-negocio.com');
   ```

5. Desde la raíz del proyecto, vincula Supabase CLI y despliega la función protegida de administración:

   ```sh
   supabase link --project-ref TU_PROJECT_REF
   supabase functions deploy manage-sellers
   ```

   Supabase Edge Functions proporciona `SUPABASE_SERVICE_ROLE_KEY` en el servidor. Si tu configuración no la proporciona, guárdala como secreto de la función en Supabase; nunca la pongas en `supabase-config.js`.
6. No habilites el registro público. Después de crear y promover la cuenta administradora inicial, podrá crear, editar nombre/correo/contraseña y eliminar vendedores desde **Vendedores** en la aplicación.
7. Copia el **Project URL** y la clave **anon/public** (nunca `service_role`) en `supabase-config.js`.

La primera vez que el administrador inicie sesión, se inicializarán los datos del negocio vacíos. Los vendedores pueden registrar ventas, definir el saldo de inicio de caja y realizar cierres. La base de datos aplica estos permisos además de ocultar las opciones restringidas en la interfaz.

## Publicar en Vercel

Importa este proyecto en Vercel como un proyecto estático, con la raíz del proyecto como directorio de salida. No se necesita comando de build. Asegúrate de incluir `supabase-config.js` en el despliegue. El archivo solo contiene la URL del proyecto y la clave pública anon; nunca guardes una clave `service_role` en el navegador. `.vercelignore` excluye la base SQLite local del despliegue público.

La función `manage-sellers` verifica la sesión y el rol `admin` antes de usar la API administrativa de Auth. Desde **Vendedores**, el administrador puede crear cuentas, editar nombre/correo y cambiar contraseña (dejándola vacía se conserva), o eliminar un vendedor. La clave privilegiada permanece únicamente en el entorno de Supabase.
