# Licorería W y A

Aplicación estática para publicar en Vercel. La autenticación y los datos compartidos usan Supabase; SQLite local queda únicamente para la descarga de respaldo del administrador.

## Preparar Supabase

1. Crea un proyecto en Supabase.
2. Ejecuta, en orden, todas las migraciones de `supabase/migrations` en **SQL Editor**. Si ya tienes la aplicación configurada, ejecuta las migraciones pendientes en orden; `202612160001_credit_sales.sql` habilita las ventas al crédito y sus cobros, y `202612160002_cancel_credit_sales.sql` permite cancelar créditos sin abonos y devolver sus productos al stock.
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

La primera vez que el administrador inicie sesión, se inicializarán los datos del negocio vacíos. Los vendedores pueden registrar ventas, definir el saldo de inicio de caja y realizar cierres. Para vender al crédito, selecciona **Crédito** e indica el cliente; los cobros parciales se registran desde la lista de saldos pendientes y se suman a caja solo en la fecha en que se cobran. Un crédito sin abonos se puede cancelar y sus productos vuelven al stock; los que ya tengan cobros no se pueden cancelar desde esta opción. La base de datos aplica estos permisos además de ocultar las opciones restringidas en la interfaz.

## Publicar en Vercel

Importa este proyecto en Vercel como un proyecto estático, con la raíz del proyecto como directorio de salida. No se necesita comando de build. Asegúrate de incluir `supabase-config.js` en el despliegue. El archivo solo contiene la URL del proyecto y la clave pública anon; nunca guardes una clave `service_role` en el navegador. `.vercelignore` excluye la base SQLite local del despliegue público.

La función `manage-sellers` verifica la sesión y el rol `admin` antes de usar la API administrativa de Auth. Desde **Vendedores**, el administrador puede crear cuentas, editar nombre/correo y cambiar contraseña (dejándola vacía se conserva), o eliminar un vendedor. La clave privilegiada permanece únicamente en el entorno de Supabase.
