import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const response = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

const normalizeEmail = (value: unknown) =>
  typeof value === "string" ? value.trim().toLowerCase() : "";

const validEmail = (email: string) => /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email);

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (request.method !== "POST") {
    return response({ error: "Método no permitido." }, 405);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const authorization = request.headers.get("Authorization");
  if (!supabaseUrl || !anonKey || !serviceRoleKey) {
    console.error("Faltan variables de entorno de Supabase para manage-sellers.");
    return response({ error: "La función no está configurada en Supabase." }, 500);
  }
  if (!authorization?.startsWith("Bearer ")) {
    return response({ error: "Debes iniciar sesión como administrador." }, 401);
  }

  try {
    const callerClient = createClient(supabaseUrl, anonKey, {
      global: { headers: { Authorization: authorization } },
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const token = authorization.slice("Bearer ".length);
    const { data: userData, error: userError } = await callerClient.auth.getUser(token);
    if (userError || !userData.user) {
      return response({ error: "La sesión no es válida." }, 401);
    }

    const serviceClient = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: callerProfile, error: profileError } = await serviceClient
      .from("profiles")
      .select("role")
      .eq("id", userData.user.id)
      .single();
    if (profileError || callerProfile?.role !== "admin") {
      return response({ error: "Solo el administrador puede gestionar vendedores." }, 403);
    }

    const body = await request.json();
    const action = body?.action;

    if (action === "list") {
      const users = [];
      for (let page = 1; ; page += 1) {
        const { data, error } = await serviceClient.auth.admin.listUsers({
          page,
          perPage: 1000,
        });
        if (error) throw error;
        users.push(...data.users);
        if (data.users.length < 1000) break;
      }

      const { data: sellers, error } = await serviceClient
        .from("profiles")
        .select("id, display_name")
        .eq("role", "seller");
      if (error) throw error;

      const usersById = new Map(users.map((user) => [user.id, user]));
      return response({
        sellers: sellers.map((seller) => ({
          id: seller.id,
          name: seller.display_name,
          email: usersById.get(seller.id)?.email ?? "",
        })),
      });
    }

    if (action === "create") {
      const name = typeof body.name === "string" ? body.name.trim() : "";
      const email = normalizeEmail(body.email);
      const password = typeof body.password === "string" ? body.password : "";
      if (!name || name.length > 120 || !validEmail(email) || password.length < 8) {
        return response({
          error: "Ingresa nombre, correo válido y contraseña de al menos 8 caracteres.",
        }, 400);
      }

      const { data, error } = await serviceClient.auth.admin.createUser({
        email,
        password,
        email_confirm: true,
        user_metadata: { display_name: name },
      });
      if (error) throw error;
      if (!data.user) throw new Error("Supabase no devolvió el usuario creado.");

      const { error: saveProfileError } = await serviceClient
        .from("profiles")
        .upsert({ id: data.user.id, role: "seller", display_name: name });
      if (saveProfileError) {
        const { error: rollbackError } = await serviceClient.auth.admin.deleteUser(data.user.id);
        if (rollbackError) {
          console.error("No se pudo revertir la creación tras fallar el perfil.", rollbackError);
        }
        throw saveProfileError;
      }
      return response({ seller: { id: data.user.id, name, email } }, 201);
    }

    const sellerId = typeof body.id === "string" ? body.id : "";
    if (!sellerId) {
      return response({ error: "Falta el identificador del vendedor." }, 400);
    }
    const { data: sellerProfile, error: sellerProfileError } = await serviceClient
      .from("profiles")
      .select("id, role")
      .eq("id", sellerId)
      .single();
    if (sellerProfileError || sellerProfile?.role !== "seller") {
      return response({ error: "No se encontró ese vendedor." }, 404);
    }

    if (action === "update") {
      const name = typeof body.name === "string" ? body.name.trim() : "";
      const email = normalizeEmail(body.email);
      const password = typeof body.password === "string" ? body.password : "";
      if (!name || name.length > 120 || !validEmail(email) || (password && password.length < 8)) {
        return response({
          error: "Ingresa nombre, correo válido y, si cambias la contraseña, usa al menos 8 caracteres.",
        }, 400);
      }

      const attributes: {
        email: string;
        email_confirm: boolean;
        user_metadata: { display_name: string };
        password?: string;
      } = {
        email,
        email_confirm: true,
        user_metadata: { display_name: name },
      };
      if (password) attributes.password = password;

      const { error: updateUserError } = await serviceClient.auth.admin.updateUserById(
        sellerId,
        attributes,
      );
      if (updateUserError) throw updateUserError;
      const { error: updateProfileError } = await serviceClient
        .from("profiles")
        .update({ display_name: name })
        .eq("id", sellerId)
        .eq("role", "seller");
      if (updateProfileError) throw updateProfileError;
      return response({ seller: { id: sellerId, name, email } });
    }

    if (action === "delete") {
      if (sellerId === userData.user.id) {
        return response({ error: "No puedes eliminar tu propia cuenta." }, 400);
      }
      const { error } = await serviceClient.auth.admin.deleteUser(sellerId);
      if (error) throw error;
      return response({ deleted: true });
    }

    return response({ error: "Acción no reconocida." }, 400);
  } catch (error) {
    console.error("Error en manage-sellers:", error);
    return response({
      error: error instanceof Error ? error.message : "Error interno al gestionar vendedores.",
    }, 500);
  }
});
