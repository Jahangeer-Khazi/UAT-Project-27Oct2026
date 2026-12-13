import { LightningElement, api , track} from 'lwc';
import { NavigationMixin } from 'lightning/navigation';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import sendEnvelope from '@salesforce/apex/EmbeddedSigningController.sendEnvelope';
import getEmbeddedSigningUrl from '@salesforce/apex/EmbeddedSigningController.getEmbeddedSigningUrl';
import getRecipientPreviewUrl from '@salesforce/apex/EmbeddedSigningController.getRecipientPreviewUrl';
import LightningConfirm from 'lightning/confirm';
import getCustomerEmailDetails from '@salesforce/apex/EmbeddedSigningController.getCustomerEmailDetails';
import sendEnvelopeToCustomerEmail from '@salesforce/apex/EmbeddedSigningController.sendEnvelopeToCustomerEmail';
import startPackDownload from '@salesforce/apex/EmbeddedSigningController.startPackDownload';
import getPackDownloadStatus from '@salesforce/apex/EmbeddedSigningController.getPackDownloadStatus';
import getEnvelopeDocuments from '@salesforce/apex/DocuSignDocumentViewerController.getEnvelopeDocuments';
import getDocumentFile from '@salesforce/apex/DocuSignDocumentViewerController.getDocumentFile';
import createDraft from '@salesforce/apex/DocuSignSelectedDocumentsSender.createDraft';
import sendSelectedDocuments from '@salesforce/apex/DocuSignSelectedDocumentsSender.sendSelectedDocuments';
import getAlreadySignedDocuments from '@salesforce/apex/DocuSignSelectedDocumentsSender.getAlreadySignedDocuments';

const POLL_INTERVAL_MS = 3000;
const POLL_MAX_ATTEMPTS = 60; // about 3 minutes

// View Documents: all Manager's Cheque pages are shown as ONE row (ila and Alburaq file names)
const MANAGER_CHEQUE_PATTERN = /manager['\u2019]?s[\s_]+cheque/i;
const MANAGER_CHEQUE_KEY = 'manager-cheque-group';
const MANAGER_CHEQUE_NAME = "Manager's Cheque";
const CERTIFICATE_DOCUMENT_ID = 'certificate';
 
export default class LWC04_TestDocuSignEmbeddedSigning extends NavigationMixin(LightningElement) {
 

   channel = 'In-App';
   channelPreview = 'Preview';
   @api recordId;   

    @track loadingSpinner = false;
    @track envelopeId;
    @track processingTime;
    @track resultLabel;
    @track statusMessage;
    startTime;

    // View Documents table
    // [{ key, documentId, name, selected, isCertificate }] plus ONE Manager's Cheque group entry:
    // { key: MANAGER_CHEQUE_KEY, isGroup: true, documentId (cheque 1), name, selected, expanded,
    //   children: [{ key, documentId, name, fileName, selected }] }
    // Each cheque page can be ticked on its own (Preview / Download of that page). The group row is ticked only when
    // ALL cheques are ticked, and only then are the cheques sent to the customer (all or none).
    @track documents = [];
    documentsEnvelopeId;
    documentsStatus;
    showDocuments = false;
    // Confirmation pop-up of "Send to Customer by Email" (null = closed)
    @track confirmDialog = null;
    pendingSend = null;             // { names, includeCheques } sent when the user confirms
    focusConfirm = false;

    isConnected = false;
    connectedCallback() {
        this.isConnected = true;
    }

    disconnectedCallback() {
        // stops any pack-download polling when the user leaves the page
        this.isConnected = false;
    }

    // ---------- Send for Signature (embedded signing session) ----------
    handleClick() {
        this.startProcessing();

        sendEnvelope({ recordId: this.recordId, channel: this.channel })
            .then((envelopeId) => {
                if (!envelopeId) {
                    throw new Error('The DocuSign envelope was not created. Check the System Action logs on the Case.');
                }
                this.envelopeId = envelopeId;
                this.resultLabel = 'Embedded signing session';
                return getEmbeddedSigningUrl({
                    envId: envelopeId,
                    url: window.location.href
                });
            })
            .then((signingUrl) => {
                this.stopProcessing();
                this.openInNewTab(signingUrl, 'DocuSign signing session');
            })
            .catch((error) => this.handleError(error));
    }

    // ---------- Preview Documents (draft, cannot be signed) ----------
    handlePreviewClick() {
        this.startProcessing();

        sendEnvelope({ recordId: this.recordId, channel: this.channelPreview })
            .then((envelopeId) => {
                if (!envelopeId) {
                    throw new Error('The DocuSign envelope was not created. Check the System Action logs on the Case.');
                }
                this.envelopeId = envelopeId;
                this.resultLabel = 'Preview (draft, not sent)';
                return getRecipientPreviewUrl({
                    envId: envelopeId,
                    url: window.location.href
                });
            })
            .then((previewUrl) => {
                this.stopProcessing();
                this.openInNewTab(previewUrl, 'DocuSign preview');
            })
            .catch((error) => this.handleError(error));
    }

    // ---------- Send to Customer by Email ----------
    async handleSendEmail() {
        let customer;
        try {
            this.loadingSpinner = true;
            customer = await getCustomerEmailDetails({ recordId: this.recordId });
        } catch (error) {
            this.handleError(error);
            return;
        }
        this.loadingSpinner = false;

        if (!customer || !customer.email) {
            this.showToast('No customer email', 'The customer has no email address on this Case. Add it before sending.', 'error');
            return;
        }

        const confirmed = await LightningConfirm.open({
            label: 'Send documents to customer',
            message: `DocuSign will email the full loan document pack to ${customer.name || 'the customer'} at ${customer.email} for signing. Continue?`,
            theme: 'warning'
        });
        if (!confirmed) {
            return;
        }

        this.startProcessing();
        try {
            const envelopeId = await sendEnvelopeToCustomerEmail({ recordId: this.recordId });
            if (!envelopeId) {
                throw new Error('The DocuSign envelope could not be sent. Check the System Action logs on the Case.');
            }
            this.envelopeId = envelopeId;
            this.resultLabel = `Sent by email to ${customer.email}`;
            this.stopProcessing();
            this.showToast('Documents sent', `DocuSign has emailed the loan documents to ${customer.email}.`, 'success');
        } catch (error) {
            this.handleError(error);
        }
    }

    // ---------- Download Pack (unsigned, with pre-filled values) ----------
    async handleDownloadPack() {
        this.startProcessing();
        this.statusMessage = 'Preparing documents... this can take up to a minute.';
        try {
            const started = await startPackDownload({ recordId: this.recordId });
            this.envelopeId = started.envelopeId;
            //this.resultLabel = 'Unsigned loan pack';

            const result = await this.waitForPack(started.jobId);
            this.stopProcessing();
            this.downloadFile(result.contentDocumentId);
            this.showToast('Documents ready', `${result.title} is downloading and has been saved to the Case Files.`, 'success');
        } catch (error) {
            this.handleError(error);
        }
    }

    async waitForPack(jobId) {
        for (let attempt = 0; attempt < POLL_MAX_ATTEMPTS; attempt++) {
            if (!this.isConnected) {
                throw new Error('Download stopped because the page was closed. The file will still be saved to the Case Files.');
            }
            // eslint-disable-next-line no-await-in-loop
            await this.wait(POLL_INTERVAL_MS);
            // eslint-disable-next-line no-await-in-loop
            const result = await getPackDownloadStatus({ jobId, recordId: this.recordId });
            if (result.status === 'Ready') {
                return result;
            }
            if (result.status === 'Failed') {
                throw new Error(result.message || 'The documents could not be downloaded.');
            }
        }
        throw new Error('The documents are taking longer than expected. When ready, they will appear in the Case Files.');
    }

    wait(ms) {
        // eslint-disable-next-line @lwc/lwc/no-async-operation
        return new Promise((resolve) => setTimeout(resolve, ms));
    }

    downloadFile(contentDocumentId) {
        this[NavigationMixin.Navigate]({
            type: 'standard__webPage',
            attributes: { url: `/sfc/servlet.shepherd/document/download/${contentDocumentId}` }
        }, false);
    }

    // ---------- View Documents (one row per document of the latest sent envelope) ----------
    async handleViewDocuments() {
        this.startProcessing();
        this.showDocuments = false;
        this.documents = [];
        this.statusMessage = 'Loading the documents from DocuSign...';
        try {
            const result = await getEnvelopeDocuments({ recordId: this.recordId });
            this.stopProcessing();
            this.documentsEnvelopeId = result.envelopeId;
            this.documentsStatus = result.status;
            this.documents = this.buildDocumentEntries(result.documents || []);
            this.showDocuments = true;
        } catch (error) {
            this.handleError(error);
        }
    }

    closeDocuments() {
        if (this.isBusy || this.confirmDialog) {
            return; // a document is being fetched
        }
        this.showDocuments = false;
        this.documents = [];
    }

    handleModalKeydown(event) {
        if (event.key === 'Escape') {
            this.closeDocuments();
        }
    }

    // Groups the Manager's Cheque pages (one DocuSign document per page) into one entry, at the first cheque's position
    buildDocumentEntries(documents) {
        const entries = [];
        let group = null;
        documents.forEach((d) => {
            if (MANAGER_CHEQUE_PATTERN.test(d.name || '')) {
                if (!group) {
                    group = {
                        key: MANAGER_CHEQUE_KEY,
                        isGroup: true,
                        documentId: d.documentId,
                        name: MANAGER_CHEQUE_NAME,
                        selected: false,
                        expanded: false,
                        children: []
                    };
                    entries.push(group);
                }
                group.children.push({ documentId: d.documentId });
            } else {
                entries.push({
                    key: d.documentId,
                    documentId: d.documentId,
                    name: d.name,
                    selected: false,
                    isCertificate: d.documentId === CERTIFICATE_DOCUMENT_ID
                });
            }
        });
        if (group) {
            const total = group.children.length;
            group.children = group.children.map((c, i) => ({
                key: `cheque-${c.documentId}`,
                documentId: c.documentId,
                name: `Cheque ${i + 1} of ${total}`,
                fileName: `${MANAGER_CHEQUE_NAME} ${i + 1} of ${total}`,
                selected: false
            }));
        }
        return entries;
    }

    get documentRows() {
        const rows = [];
        this.documents.forEach((d, index) => {
            const actionsDisabled = !d.selected || this.isBusy;
            if (d.isGroup) {
                const total = d.children.length;
                rows.push({
                    ...d,
                    serialNo: index + 1,
                    rowClass: 'slds-hint-parent docs-group-row',
                    actionsDisabled,
                    pageLabel: total === 1 ? '1 page' : `${total} pages`,
                    chevronIcon: d.expanded ? 'utility:chevrondown' : 'utility:chevronright',
                    chevronLabel: d.expanded ? 'Hide the cheque pages' : 'Show each cheque page',
                    actionTitle: `Opens Cheque 1 of ${total}. Expand the row to see each cheque.`
                });
                if (d.expanded) {
                    d.children.forEach((c) => {
                        rows.push({
                            ...c,
                            isChild: true,
                            actionsDisabled: !c.selected || this.isBusy
                        });
                    });
                }
            } else {
                rows.push({
                    ...d,
                    serialNo: index + 1,
                    rowClass: 'slds-hint-parent',
                    actionsDisabled,
                    actionTitle: null
                });
            }
        });
        return rows;
    }

    get hasDocuments() {
        return this.documents.length > 0;
    }

    get allSelected() {
        return this.documents.length > 0 && this.documents.every((d) => d.selected);
    }

    get chequeGroup() {
        return this.documents.find((d) => d.isGroup);
    }

    // Ticked documents that can be sent (the Certificate of Completion is created by DocuSign, it is never sent)
    get sendableNames() {
        return this.documents.filter((d) => d.selected && !d.isGroup && !d.isCertificate).map((d) => d.name);
    }

    get sendChequeGroup() {
        const group = this.chequeGroup;
        return !!(group && group.selected);
    }

    get sendSelectedDisabled() {
        return this.isBusy || (this.sendableNames.length === 0 && !this.sendChequeGroup);
    }

    get selectionSummary() {
        const count = this.documents.filter((d) => d.selected).length;
        const group = this.chequeGroup;
        const chequesTicked = group ? group.children.filter((c) => c.selected).length : 0;
        let summary = count === 1 ? '1 document selected' : `${count} documents selected`;
        if (count === 0) {
            summary = 'No documents selected';
        }
        if (this.sendChequeGroup) {
            const total = group.children.length;
            summary += ` (incl. ${total} Manager's Cheque ${total === 1 ? 'page' : 'pages'})`;
        } else if (chequesTicked > 0) {
            summary += ` · ${chequesTicked} of ${group.children.length} Manager's Cheques ticked for Preview / Download`
                + ' (tick all to send them)';
        }
        return summary;
    }

    // Ticking / unticking the Manager's Cheque row ticks / unticks every cheque page
    handleDocumentSelect(event) {
        const key = event.target.dataset.key;
        const checked = event.target.checked;
        this.documents = this.documents.map((d) => (d.key === key ? this.withSelection(d, checked) : d));
    }

    // One cheque page; the group row is ticked only when all cheque pages are ticked
    handleChequeSelect(event) {
        const key = event.target.dataset.key;
        const checked = event.target.checked;
        this.documents = this.documents.map((d) => {
            if (!d.isGroup) {
                return d;
            }
            const children = d.children.map((c) => (c.key === key ? { ...c, selected: checked } : c));
            return { ...d, children, selected: children.every((c) => c.selected) };
        });
    }

    handleSelectAll(event) {
        const checked = event.target.checked;
        this.documents = this.documents.map((d) => this.withSelection(d, checked));
    }

    withSelection(entry, checked) {
        if (entry.isGroup) {
            return { ...entry, selected: checked, children: entry.children.map((c) => ({ ...c, selected: checked })) };
        }
        return { ...entry, selected: checked };
    }

    handleToggleGroup() {
        this.documents = this.documents.map((d) => (d.isGroup ? { ...d, expanded: !d.expanded } : d));
    }

    handleDocumentPreview(event) {
        this.openDocument(event.target.dataset.id, 'preview');
    }

    handleDocumentDownload(event) {
        this.openDocument(event.target.dataset.id, 'download');
    }

    // The document (or one cheque page) with this DocuSign id, and whether its row is ticked
    findDocument(documentId) {
        for (const d of this.documents) {
            if (d.isGroup) {
                const page = d.children.find((c) => c.documentId === documentId);
                if (page) {
                    return { documentId, name: page.fileName, selected: page.selected };
                }
            } else if (d.documentId === documentId) {
                return d;
            }
        }
        return null;
    }

    async openDocument(documentId, mode) {
        const doc = this.findDocument(documentId);
        if (!doc || !doc.selected) {
            this.showToast('Select the document', 'Tick the checkbox of the document first.', 'warning');
            return;
        }
        this.loadingSpinner = true;
        this.statusMessage = `Getting "${doc.name}" from DocuSign...`;
        try {
            const file = await getDocumentFile({
                recordId: this.recordId,
                envelopeId: this.documentsEnvelopeId,
                documentId: doc.documentId,
                documentName: doc.name
            });
            this.loadingSpinner = false;
            this.statusMessage = null;
            if (mode === 'preview') {
                this.previewFile(file.contentDocumentId);
            } else {
                this.downloadFile(file.contentDocumentId);
                this.showToast('Downloading', `${doc.name} is downloading to your computer.`, 'success');
            }
        } catch (error) {
            this.handleError(error);
        }
    }

    // ---------- Send to Customer by Email: ONLY the ticked documents (modal footer) ----------
    async handleSendSelected() {
        const names = this.sendableNames;
        const includeCheques = this.sendChequeGroup;
        if (names.length === 0 && !includeCheques) {
            this.showToast('Select documents', 'Tick at least one document to send.', 'warning');
            return;
        }

        let customer;
        try {
            this.loadingSpinner = true;
            customer = await getCustomerEmailDetails({ recordId: this.recordId });
        } catch (error) {
            this.handleError(error);
            return;
        }
        this.loadingSpinner = false;
        if (!customer || !customer.email) {
            this.showToast('No customer email', 'The customer has no email address on this Case. Add it before sending.', 'error');
            return;
        }

        // Which of the ticked documents the customer has already signed (any Completed envelope of the Case)
        let signed;
        try {
            this.loadingSpinner = true;
            this.statusMessage = 'Checking which documents are already signed...';
            signed = (await getAlreadySignedDocuments({ recordId: this.recordId })) || {};
        } catch (error) {
            this.handleError(error);
            return;
        }
        this.loadingSpinner = false;
        this.statusMessage = null;

        const items = names.map((name) => this.confirmItem(name, name, signed[name.trim().toLowerCase()]));
        if (includeCheques) {
            const total = this.chequeGroup.children.length;
            items.push(this.confirmItem(MANAGER_CHEQUE_KEY, `${MANAGER_CHEQUE_NAME} (${total} ${total === 1 ? 'page' : 'pages'})`,
                signed[MANAGER_CHEQUE_KEY]));
        }
        const signedCount = items.filter((i) => i.isSigned).length;
        let warning = null;
        if (signedCount > 0) {
            warning = signedCount === items.length
                ? (items.length === 1 ? 'The customer has already signed this document.' : 'The customer has already signed these documents.')
                : `The customer has already signed ${signedCount} of these ${items.length} documents (marked below).`;
        }
        this.pendingSend = { names, includeCheques };
        this.confirmDialog = {
            isWarning: signedCount > 0,
            title: signedCount > 0 ? (signedCount === 1 && items.length === 1 ? 'Document already signed' : 'Documents already signed')
                : 'Send selected documents to customer',
            warning,
            customerName: customer.name || 'the customer',
            email: customer.email,
            countText: items.length === 1 ? 'this document' : `these ${items.length} documents`,
            items,
            certificateTicked: this.documents.some((d) => d.selected && d.isCertificate),
            question: signedCount > 0 ? 'Send for signing again?' : 'Continue?',
            okLabel: signedCount > 0 ? 'Send again' : 'OK'
        };
        this.focusConfirm = true;
    }

    confirmItem(key, label, signedInfo) {
        return {
            key,
            label,
            isSigned: !!signedInfo,
            signedOn: signedInfo ? signedInfo.signedOn : null,
            signedByText: signedInfo && signedInfo.signedBy ? ` by ${signedInfo.signedBy}` : ''
        };
    }

    renderedCallback() {
        if (this.focusConfirm) {
            const cancel = this.template.querySelector('.docs-confirm-cancel');
            if (cancel) {
                this.focusConfirm = false;
                cancel.focus();
            }
        }
    }

    handleConfirmCancel() {
        this.confirmDialog = null;
        this.pendingSend = null;
    }

    handleConfirmKeydown(event) {
        event.stopPropagation();
        if (event.key === 'Escape') {
            this.handleConfirmCancel();
        }
    }

    handleConfirmOk() {
        const pending = this.pendingSend;
        this.confirmDialog = null;
        this.pendingSend = null;
        if (pending) {
            this.sendSelected(pending.names, pending.includeCheques);
        }
    }

    async sendSelected(names, includeCheques) {
        this.loadingSpinner = true;
        this.statusMessage = 'Preparing the documents in DocuSign...';
        try {
            const draftEnvelopeId = await createDraft({ recordId: this.recordId });
            if (!draftEnvelopeId) {
                throw new Error('The documents could not be generated. Check the System Action logs on the Case '
                    + '(for example a missing simulation reference).');
            }
            this.statusMessage = 'Sending the selected documents to the customer... this can take up to a minute.';
            const result = await sendSelectedDocuments({
                recordId: this.recordId,
                draftEnvelopeId,
                documentNames: names,
                includeManagerCheques: includeCheques
            });
            if (!result || !result.success) {
                throw new Error((result && result.message) || 'The documents could not be sent.');
            }
            this.loadingSpinner = false;
            this.statusMessage = null;
            this.documents = this.documents.map((d) => this.withSelection(d, false));
            this.showToast('Documents sent', result.message, 'success');
        } catch (error) {
            this.handleError(error);
        }
    }

    previewFile(contentDocumentId) {
        this[NavigationMixin.Navigate]({
            type: 'standard__namedPage',
            attributes: { pageName: 'filePreview' },
            state: { selectedRecordId: contentDocumentId }
        });
    }

    // ---------- helpers ----------
    openInNewTab(url, description) {
        const newWindow = window.open(url, '_blank');
        if (newWindow) {
            newWindow.focus();
        } else {
            this.showToast('Pop-up blocked', `Allow pop-ups for Salesforce to open the ${description}.`, 'warning');
        }
    }

    get isBusy() {
        return this.loadingSpinner;
    }

    startProcessing() {
        this.loadingSpinner = true;
        this.envelopeId = null;
        this.processingTime = null;
        this.resultLabel = null;
        this.statusMessage = null;
        this.startTime = performance.now();
    }

    stopProcessing() {
        this.processingTime = ((performance.now() - this.startTime) / 1000).toFixed(2);
        this.loadingSpinner = false;
        this.statusMessage = null;
    }

    handleError(error) {
        this.loadingSpinner = false;
        this.statusMessage = null;
        const message = (error && error.body && error.body.message) || (error && error.message) || 'Unknown error';
        console.error('DocuSign error:', error);
        this.showToast('DocuSign error', message, 'error');
    }

    showToast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }
}
