# iFood

Loja aberta no iFood em 17/12/2026. Este arquivo registra como o iFood está ligado ao sistema
(PDV + retaguarda + banco). A fonte da verdade é o banco: produtos.no_ifood e produtos.preco_ifood.

## Como funciona no dia a dia

1. **Cadastro do produto (retaguarda → Produtos → Editar):** marque **🛵 Vende no iFood** e preencha
   **Preço no iFood**. O formulário mostra quanto sobra depois da taxa. Na lista de produtos, o filtro
   **🛵 No iFood** mostra só o que está no app.
2. **Pedido chegou pelo iFood (PDV, no balcão):** lance os itens e aperte **🛵 PEDIDO IFOOD**.
   Os preços viram os do iFood, pede o **número do pedido no iFood** (não deixa lançar o mesmo duas vezes),
   e a venda baixa o estoque como qualquer outra.
3. **Caixa:** o iFood **não entra na conferência da gaveta** (o dinheiro vem no repasse do iFood).
   O relatório do caixa mostra à parte: total iFood, nº de pedidos, taxa estimada e repasse aproximado.
4. **Retaguarda → Pedidos / Relatório de vendas:** o pedido aparece com origem `ifood` e forma "🛵 iFood".

## Configurações (tabela `configuracoes`)

| Chave | Valor | Para quê |
|---|---|---|
| `ifood_taxa_percent` | 26.2 | Taxa do iFood por venda (Plano Entrega ≈ 26,2%; Básico ≈ 15,2%). Ajuste se o contrato for outro. |
| `ifood_descricao` | texto de 375 caracteres | Descrição da loja no app (limite 400). |

## Catálogo no iFood (17/12/2026)

| ID | Produto | Preço loja | **Preço iFood** |
|---|---|---|---|
| 634 | Heineken lata 350ml | R$ 15 | **R$ 15** |
| 635 | Corona lata 350ml | R$ 15 | **R$ 15** |
| 758 | Brahma lata 350ml | R$ 10 | **R$ 10** |
| 408 | Água mineral 510ml (no iFood: Minalba 500ml) | R$ 5 | **R$ 8** |
| 768 | Macarrão Parati parafuso 400g (no iFood: "Caseiro Parati 500g") | R$ 7 | **R$ 12** |
| 647 | Vodka Orloff 1L | R$ 100 | a definir (sem preço iFood = usa o da loja) |

Estratégia: preço cheio mais alto na entrada, para depois rodar campanhas de desconto do iFood.

## Próximo passo (integração automática)

Hoje o pedido do iFood é lançado à mão no PDV. Para os pedidos caírem sozinhos no PDV e o estoque/preço
subir sozinho para o iFood, é preciso a **API de parceiros do iFood (Merchant API)**: cadastro no Portal do
Desenvolvedor iFood, um app aprovado e as credenciais (client id/secret) da loja.

## Código PDV no iFood

Na aba **Cardápio → PDV** do Portal do Parceiro cada item tem um "código PDV". Hoje todos estão com
`XGAHTQ`. Esse código precisa ser único por item e igual ao ID do produto aqui no sistema
(coluna ID acima), para a integração saber qual produto baixar do estoque.

## Envio automático do catálogo (API iFood)

- Rodar: `select public.ifood_chamar('catalogo');` (teste: `'{"limite":3}'`).
- Envia todos os produtos com `no_ifood = true` para a loja marcada como ativa em `ifood_merchants`, com:
  - categoria (`ifood_categoria_de`);
  - nome;
  - `preco_ifood`;
  - código PDV = id do produto;
  - estoque (disponível se > 0).
- Resultado por item em `ifood_itens` (coluna `erro`), resumo em `ifood_eventos`.
- Enviar de novo atualiza os mesmos itens, sem duplicar.
- 18/12/2026: 144 itens enviados para a loja de teste MKT-v1, 0 falhas.

## Pedidos do iFood no PDV (automático)

- A cada 30 s o banco (pg_cron `ifood-polling`) busca os eventos no iFood. Isso também mantém a loja aberta no app.
- Os pedidos ficam em `ifood_pedidos`.
- No PDV, o botão **🛵 iFood** pisca e toca um som quando chega pedido novo.
  - **Aceitar**: lança a venda (forma iFood, baixa o estoque, fora da gaveta) e confirma no iFood.
  - **Pronto p/ retirada**: quando o iFood entrega. **Saiu p/ entrega**: quando a entrega é nossa.
  - **Cancelar/Recusar**: usa os motivos do próprio iFood.
- Se o iFood cancelar, a venda é cancelada sozinha e o estoque volta.
- Cada ação fica em `ifood_eventos`; o erro de um pedido aparece no card do PDV.
